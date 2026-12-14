# Report — provision-profiles (branch `feat/provision-profiles`, base `c2e76cf`)

Perfis Plex/Jellyfin no manifesto do provision + lane E2E por flavor. O motor
no nervature segue **genérico**: todo dado de flavor (fileset do compose,
`--stack` do events, conf base do nginx) está declarado em `provision.yaml`;
nenhum arquivo de nervature foi tocado, nem `setup.sh` / `.sh` de
provisionamento (leitura apenas). Nada de `/opt/stacks`, projeto `anime2`,
portas de produção ou mídia real; nenhum container foi criado.

## O que entrou

- `provision.yaml` — por perfil: `compose_files` (lista base ordenada, sem
  overlay de vpn/nginx-conf), `stack_flavor`, `nginx_base`; `media_server`,
  `anime` e `requires_secret` mantidos. Nenhum segredo/valor de runtime.
- `scripts/e2e-provision.sh` — flavor por `E2E_FLAVOR=anideck|plex|jellyfin`
  (default anideck). Os três dados de flavor são lidos do `provision.yaml`
  (fonte única, a mesma do engine) e validados: nome de compose file, arquivo
  existente, `nginx_base` dentro de `nginx/`. A lane executa os renders do
  flavor pedido (events com o `--stack` do manifesto; nginx a partir do
  `nginx_base` do manifesto, com o passo headless só no headless; settings do
  transmission; warp) e compara os binds do `docker compose config --format
  json` contra uma lista **pinada por flavor** (multiconjunto path+tipo, com
  multiplicidade entre services). O fileset usado é
  `compose_files` + `docker-compose.nginx-conf.yml` + overlays de vpn (regra do
  engine, não declarada no manifesto).
- `scripts/tests/provision-yaml.test.sh` — exige os três campos por perfil com
  igualdade exata (e ordem) das listas/valores do spec, vocabulário de chaves
  fechado por perfil, ausência de overlay vpn/nginx-conf na lista declarada e
  existência real de cada arquivo citado.
- `scripts/tests/provision-e2e.test.sh` — casos por flavor: flavor inválido
  recusado nomeando o valor (`emby`, `headless`), RED de bind por flavor
  (`plex` sem `stack/config`, `jellyfin` sem `stack/jellyfin/config`), GREEN
  config-only nos três (binds, `--stack` do events, `default_server` no bloco
  do flavor, nome LAN sem sufixo, resumo com flavor), e mutações de fileset
  que reprovam nomeando `DIVERGE` (bind removido, multiplicidade maior/menor).
- `TODO.md` (PPM1 por etapa) e este report.

## Medido

- `bash scripts/tests/provision-yaml.test.sh` → `CHECKS=63 FAILS=0`, exit 0.
- `bash scripts/tests/provision-e2e.test.sh` → `88 checks, 0 failed`, exit 0
  (4,4 s de user time; roda a lane 12× em cópia temporária).
- Lane config-only, `E2E_NO_VPN=1`: anideck `checks=29 binds=13`; plex
  `checks=28 binds=15`; jellyfin `checks=28 binds=17` — todos exit 0, temp
  removido no teardown (`3,0M` por run). *(Rodada 0; os números atuais do
  jellyfin estão em "Fix round 1 — Resolvido": 30/14.)*
- Lane default (com VPN/warp): anideck `checks=33 binds=14`, exit 0.
- RED antes do verde (medido contra a base `c2e76cf` com os testes novos):
  - manifesto antigo × contrato novo → `CHECKS=63 FAILS=9`, um FAIL nomeado
    por campo ausente (`profile anideck compose_files exactly the base order ::
    got=None`, idem `stack_flavor`/`nginx_base` nos três perfis);
  - lane antiga × contrato novo → `E2E_FLAVOR=plex` aceito com `rc=0`,
    `default_server` fora do bloco do flavor, `DIVERGE` sem nome de flavor,
    e nenhuma recusa de flavor inválido;
  - bind removido do fileset esperado (verde atual): sem
    `stack/transmission/on-torrent-done.sh` → exit 1 `DIVERGE faltando
    stack/transmission/on-torrent-done.sh (file)`; plex sem `stack/config` →
    `DIVERGE faltando stack/config (dir)`; jellyfin sem `stack/jellyfin/config`
    → `DIVERGE faltando stack/jellyfin/config (dir)`; media ×3 / ×1 →
    `DIVERGE multiplicidade maior/menor media (dir) esperado x2 observado
    x3/x1`.
- `git diff --check` limpo; `bash -n` na lane e no ci-local ok.

## Não executado (nomeado)

- **`E2E_REAL_UP=1` em qualquer flavor**: não rodou nesta rodada. É opt-in e
  exige pull/build (plex/jellyfin ~1 GB de imagem) e saúde; ficou fora para
  não acumular imagem no host. O caminho de saúde por flavor (ingress
  `anime|plex|jellyfin.localhost`, porta do media server) está escrito mas
  **não exercitado** — tratar como não provado até um run opt-in.
- Nada de nervature, `setup.sh`, `/opt/stacks`, `anime2`, push/merge/publish/
  deploy.

## Concerns

1. **`docker-compose.jellyfin.yml` não é overlay de `docker-compose.yml`** —
   resolvido na rodada 1 de fix (seção abaixo): a lista do jellyfin passou a ser
   `[docker-compose.jellyfin.yml, docker-compose.hub.yml]`, o `plex` saiu do
   config resolvido e o binds do flavor caíram de 17 para 14. O texto original
   do finding (lista do spec com a base) fica no histórico do commit.
2. **Overlays de PTBR/player/ffmpeg fora do fileset declarado**: a lista do
   spec para anideck tem 4 arquivos; `docker-compose.translator.yml`,
   `docker-compose.player.yml` e `docker-compose.ffmpeg.yml` não entram, então
   a lane deixou de exercitar o render do player e os binds deles (media caiu
   de ×4 para ×2). Se o deploy do provision precisa desses apps, a lista do
   manifesto tem de crescer — o engine não inventa overlay.
3. `scripts/ci-local.sh` não repassa `E2E_FLAVOR` (fora dos owner paths); o
   modo `provision` do ci-local continua cobrindo só o anideck.

## Fix round 1 (review)

1. Blocking: `profiles.jellyfin.compose_files` incluía `docker-compose.yml` (Plex) + `docker-compose.jellyfin.yml`; o setup ESCOLHE um ou outro (`setup.sh:1135-1143`) e o jellyfin.yml é standalone. Corrigir para `[docker-compose.jellyfin.yml, docker-compose.hub.yml]` e pinar binds/serviços do fileset corrigido na lane.

### Resolvido (medido)

- `provision.yaml`: `profiles.jellyfin.compose_files = [docker-compose.jellyfin.yml,
  docker-compose.hub.yml]` (o arquivo standalone escolhe o flavor; a base Plex
  não entra). O anideck e o plex não mudaram.
- Lane: lista pinada do jellyfin rederivada do compose real —
  `docker compose -f docker-compose.jellyfin.yml -f docker-compose.hub.yml -f
  docker-compose.nginx-conf.yml config` agora resolve **6 services**
  (`hub,jellyfin,nginx,seerr,sonarr,transmission`, **sem `plex`**) e **14
  binds** sem VPN (15 com `stack/vpn`): bootstrap ×1, downloads ×2, media ×2,
  events.json ×1, hub-data ×1, jellyfin/config ×1, nginx ×1, nginx.generated.conf
  ×1, proxy.json ×1, seerr/config ×1, sonarr/config ×1, transmission/config ×1.
  Saíram `stack/config` e `stack/transcode` (eram do plex) e media voltou de ×3
  para ×2.
- Lane ganhou assertiva genérica de media server único: o serviço do flavor tem
  de estar no config resolvido e os outros (`plex`/`jellyfin`/nenhum no anideck)
  não podem. Contratos: `provision-yaml` com a lista exata nova; `provision-e2e`
  com a assertiva de serviços, o RED 4g (devolver `docker-compose.yml` ao
  fileset do jellyfin) e a contagem nova.
- Medido (config-only, `E2E_NO_VPN=1`): anideck `checks=32 binds=13`; plex
  `checks=30 binds=15`; jellyfin `checks=30 binds=14` — todos exit 0. Default
  com warp: anideck `36/14`; jellyfin `34/15`. `provision-yaml` 63/63 exit 0;
  `provision-e2e` **97 checks, 0 failed** exit 0 (eram 88).
- RED nomeado: `provision-yaml` novo contra a lista antiga → `FAIL - profile
  jellyfin compose_files exactly the base order :: got=['docker-compose.yml',
  'docker-compose.jellyfin.yml', 'docker-compose.hub.yml']` (1 FAIL); RED 4g →
  lane exit 1 com `servico de outro media server no config do flavor jellyfin:
  plex`.
- Continua não executado: `E2E_REAL_UP=1` em qualquer flavor (opt-in, imagem
  ~1 GB); sem push/merge/deploy; nada de nervature/`setup.sh`.

## Fix round 2 (review)

1. A lane só exigia presença do media server do flavor e ausência do outro.
2. Resolvido: conjunto EXATO de services resolvidos por flavor, pinado no código
   a partir do `docker compose config` já capturado:
   - anideck: `anideck hub nginx transmission`;
   - plex: `hub nginx plex seerr sonarr transmission`;
   - jellyfin: `hub jellyfin nginx seerr sonarr transmission`.
   Com VPN habilitada o service `vpn` (gluetun) entra na lista esperada — ele é
   acrescentado pelo overlay, não pelo fileset declarado. Divergência reprova
   nomeando esperado × observado e, no stderr, `DIVERGE servico a mais: <nome>`
   ou `DIVERGE servico a menos: <nome>`.
3. Medido: `provision-yaml` 63/63 exit 0; `provision-e2e` **95 checks, 0
   failed** exit 0 (eram 97: os 9 checks de presença/ausência viraram 1 por
   flavor, +2 RED). Lanes config-only `E2E_NO_VPN=1`: anideck `30/13`, plex
   `29/15`, jellyfin `29/14`; com VPN/warp: anideck `34/14`, plex `33/16`,
   jellyfin `33/15` — todos exit 0, teardown ok.
4. RED nomeado: injetar `extra-e2e` no `docker-compose.hub.yml` da cópia →
   exit 1 com `services do flavor divergem: esperado 'anideck hub nginx
   transmission' observado 'anideck extra-e2e hub nginx transmission'` +
   `DIVERGE servico a mais: extra-e2e`; e o 4g (base Plex de volta no fileset
   do jellyfin) reprova com `DIVERGE servico a mais: plex`. O caso com VPN
   pegou o próprio furo do pin: antes de somar `vpn` à lista, a lane reprovava
   o up com VPN (`failed=1`, observado `... transmission vpn`), agora verde.
5. Continua não executado: `E2E_REAL_UP=1` em qualquer flavor (opt-in, imagem
   ~1 GB); sem push/merge/deploy; nada de nervature/`setup.sh`.

## Fix round 2 (re-review)

1. A lane só exige presença do media server do flavor e ausência do outro (`scripts/e2e-provision.sh:586-599`); falta pinar o conjunto EXATO de serviços resolvidos (6 no jellyfin) — serviço extra não nomeado reprovaria hoje.

## Fix round 3 (re-review)

1. Caso VPN sem cobertura determinística em plex/jellyfin: registro WARP real retornou 401 e a lane parou antes da validação de serviços; suíte roda greens com E2E_NO_VPN=1. Semear `vpn/warp.conf` fixture (sintaticamente válida, chaves dummy) via env da lane nos casos VPN do contrato — config-only não sobe o gluetun, então material dummy não é executado; o caminho de registro real continua coberto pelo caso anideck já executado.

## Fix round 3 (review)

1. Finding: o caso VPN (overlay + service `vpn` no conjunto pinado) não tinha
   cobertura determinística em plex/jellyfin — o registo WARP real devolveu 401
   e a lane parava antes de validar serviços; os greens do contrato usavam
   `E2E_NO_VPN=1`.
2. Corrigido: a lane aceita `E2E_WARP_CONF_FIXTURE=<path>`. Se o path não
   existe, falha nomeando **antes** de criar temp ou chamar render. Se existe,
   copia a fixture para `vpn/warp.conf` da cópia temporária no ponto onde o
   registo real aconteceria; o `warp-register.py` é idempotente (`PrivateKey`
   presente → mantém) e não chama a rede. Fixture dummy com `[Interface]`/
   `PrivateKey`/`[Peer]`/`Endpoint` basta porque o config-only não sobe gluetun.
3. Medido: `provision-yaml` 63/63 exit 0; `provision-e2e` **109 checks, 0
   failed** exit 0 (eram 95; +14: RED do path inexistente + 3 flavors × 4
   checks + 1 needle), 7,8 s. Lane com fixture nos três flavors, exit 0:
   anideck `34 checks/14 binds`, plex `33/16`, jellyfin `33/15` — services
   exatos **com** `vpn` (`anideck hub nginx transmission vpn`; `hub nginx plex
   seerr sonarr transmission vpn`; `hub jellyfin nginx seerr sonarr
   transmission vpn`) e `stack/vpn` nos binds. `E2E_NO_VPN=1` continua
   anideck 30/13, plex 29/15, jellyfin 29/14.
4. RED nomeado: `E2E_WARP_CONF_FIXTURE=<path inexistente>` → exit 1 com
   `FAIL - E2E_WARP_CONF_FIXTURE='...' nao existe (esperado path de um arquivo de
   conf WireGuard)`, temp do run não criado (`antes=depois`).
5. Sem rede nos casos novos: o contrato asserta `semeado da fixture` e a
   ausência de `warp.conf written`. O caminho real de registo (sem fixture)
   segue **fora do contrato** — foi exercitado historicamente no default
   anideck e hoje depende da Cloudflare (401 medido nesta rodada).
6. Continua não executado: `E2E_REAL_UP=1` em qualquer flavor; sem
   push/merge/deploy; nada de nervature/`setup.sh`.
