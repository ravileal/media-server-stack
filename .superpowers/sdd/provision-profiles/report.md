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
  removido no teardown (`3,0M` por run).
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

1. **`docker-compose.jellyfin.yml` não é overlay de `docker-compose.yml`** — o
   próprio header diz que "troca o Plex pelo Jellyfin", e o `setup.sh` troca a
   base (`COMPOSE_F="-f docker-compose.jellyfin.yml"`). Com a lista do spec
   (`[docker-compose.yml, docker-compose.jellyfin.yml, docker-compose.hub.yml]`)
   o render inclui **os dois** media servers: medido `services:
   hub,jellyfin,nginx,plex,seerr,sonarr,transmission` e 17 binds contra 15 do
   plex. A frente irmã no nervature, consumindo essa lista, sobe plex junto com
   jellyfin. Não corrigi sozinho porque muda o contrato: a correção é remover
   `docker-compose.yml` da lista do jellyfin **ou** pôr `profiles: ["media"]` no
   `plex` da base. A lista ficou exatamente como o spec pediu.
2. **Overlays de PTBR/player/ffmpeg fora do fileset declarado**: a lista do
   spec para anideck tem 4 arquivos; `docker-compose.translator.yml`,
   `docker-compose.player.yml` e `docker-compose.ffmpeg.yml` não entram, então
   a lane deixou de exercitar o render do player e os binds deles (media caiu
   de ×4 para ×2). Se o deploy do provision precisa desses apps, a lista do
   manifesto tem de crescer — o engine não inventa overlay.
3. `scripts/ci-local.sh` não repassa `E2E_FLAVOR` (fora dos owner paths); o
   modo `provision` do ci-local continua cobrindo só o anideck.
