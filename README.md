# Media Stack reproduzível

> **Deploy em produção:** pela pipeline do hub (`nrv pipeline run`/API/MCP), como no ban central `/home/ravi/AGENTS.md`; os comandos manuais deste README (`setup.sh`, `docker compose ...`) são para desenvolvimento/diagnóstico local.

Plex **ou Jellyfin** + Sonarr + Transmission + nginx (reverse proxy) + VPN (WARP por padrão)
(proxy p/ trackers) — e, na variante jellyfin, **Seerr** (pedidos de mídia)
— numa network docker `media_net`.

## Flavors

- `plex` (default): `./setup.sh` — Plex com claim optional (conta plex.tv).
- `jellyfin`: `STACK=jellyfin ./setup.sh` — Jellyfin no lugar do Plex: sem claim,
  sem conta, sem Plex Pass. O compose troca o serviço (docker-compose.jellyfin.yml
  + nginx/nginx.conf.jellyfin, default server → jellyfin:8096). 1º acesso em
  http://localhost:32560 (ou :8096 direto) → define o admin e adiciona a
  biblioteca apontando pra `/animes` (path DENTRO do container).
  Inclui o **Seerr** (pedidos de mídia, fork do Overseerr p/ Jellyfin) —
  route `seerr.localhost`, já linkado com Jellyfin + Sonarr pelo setup.
- `headless`: `STACK=headless ./setup.sh` — o flavor **sem media server**: anime-tracker +
  hub + transmission + player + translator + nginx, e nada de Plex, Jellyfin, Sonarr ou
  Seerr. Os quatro nomes de media server vão para o profile `media` do compose
  (`docker-compose.headless.yml`), então o `up` não os cria; `ANIME=1` e `HUB=1` são
  implicados (sem media server, a biblioteca é a do anime-tracker). Detalhes na seção
  [Flavor headless](#flavor-headless-stackheadless).

## Bugs conhecidos

- **Sonarr v4 — re-grab não re-importa (issue #8770):** se um release (mesmo
  info-hash) já foi importado uma vez e for gravado de new depois (ex: apagou o
  file do ep e re-baixou, ou deletou/re-adicionou a série), o item some da
  queue, nunca importa e nada notifica o Jellyfin. O download até completa no
  Transmission, mas o file não vai pra biblioteca. Fix só no **Sonarr v5**
  (PR #8781). Workaround no v4: `docker restart sonarr` — o torrent completo é
  re-rastreado e importa. O customize avisa a versão em cada execução.

- **Sonarr v4 — DownloadedEpisodesScan sem path lança exceção:** o scan manual
  "all" quebra com "A path must be provided" (regressão do 4.0.16). Item preso
  na queue nessa versão = restart resolve.

## Requisitos

- Linux com Docker Engine + plugin compose (`docker compose version`) + curl
- Disco com espaço pra mídia (recomendado ext4 — NTFS não suporta hardlink e
  o Sonarr duplica file em vez de linkar; se for NTFS, veja nota no fim)
- Portas livres: 80, 32400, 32560 (80 dá pra trocar no compose)
- A árvore/checkout do media-stack nesta máquina (o provisionamento também
  clona o stack quando nenhum candidato é uma raiz válida)
- Credenciais das imagens privadas do GHCR, quando o flavor as usa
  (`GHCR_TOKEN` com `read:packages` para `ghcr.io/ravileal/anime-tracker-api`
  e `ghcr.io/ravileal/liveplay` — ver a seção de CI/E2E mais abaixo)
- Permissão de sudo no host para instalar pacotes que faltarem e aplicar
  regras de ufw quando aplicável (sem sudo sem senha, o provisionamento em
  TTY interativa fora do modo pipeline pode pedir a senha no terminal; fora
  dela, `sudo -n` falha rápido e o setup avisa e segue)

O host local sozinho basta: o token de mesh é gerado na própria máquina e
mesh **não** é pré-requisito do setup standalone — ele só entra para
interligar hubs (sincronizar eventos entre máquinas).

## Setup

```bash
./setup.sh
```

O script:
- detecta PUID/PGID do seu usuário (id -u / id -g) e a subnet da sua LAN
  (whitelist RPC do Transmission)
- pergunta onde ficam a **biblioteca de mídia** (vira `/animes` no Plex/Sonarr;
  default: `./animes`, uma folder dentro do stack — pode apontar pra outro
  disco), os **downloads de torrent** (viram `/downloads`) e o **PLEX_CLAIM**
  (optional — só pra servidor new; código em https://plex.tv/claim, expira
  em ~4 min)
- gera `.env` e `transmission/config/settings.json`
- sobe o stack (`docker compose up -d`) e configura o Sonarr via API:
  download client Transmission (host `transmission`, categoria `tv-sonarr`),
  indexer Nyaa (categoria anime) — e applies a **arquitetura de profiles por
  source** (scripts/sonarr-customize.py): 9 custom formats, 4 profiles
  (CR padrão / DSNP / AMZ / Genérico), remoção dos profiles padrão não usados,
  e a **licença BR no add** — com `HUB=1` ela é o command `license-br` do hub
  (tópico `media.added`, publicado pela notification Webhook `Hub: all events` →
  `http://hub:8095/ingest?origem=sonarr`): ao adicionar uma série, ele consulta o JustWatch
  (ofertas de streaming no BR) e troca a série pro profile da source certa
  automaticamente (Disney+ > Crunchyroll > Amazon > Netflix → genérico). O
  `setup.sh` confere por API que essa Webhook existe quando `HUB=1`. Sem hub o
  caminho direto era o `sonarr-license-br.sh`, que não existe mais neste repo.
  Requer python3 no host.
- creates a biblioteca **'Animes' (TV Shows → `/animes`) no Plex**
  (scripts/plex-library.py): a API HTTP do Plex recusa create seção (400), então
  a inserção é feita no SQLite do Plex com o container parado e um scan é
  disparado. Também seta `customConnections=https://<IP da LAN>:32400` (o app
  mobile conecta pelo TLS nativo do Plex). Se o Plex ainda estiver subindo no
  momento, rode o script depois.

Variações: `./setup.sh --yes` (aceita tudo, 1 command não-interativo),
`./setup.sh --no-up` (só gera as configs; suba depois com
`docker compose up -d` e configure o Sonarr pela UI).

**Reset do ambiente:** volta a ficar de pé, limpo e provisionado — derruba os
containers/volumes/network, apaga tudo que foi gerado (`.env`, configs dos apps,
`animes/` e `downloads/` inclusive os que ficam fora do stack) e REINSTALA com
as mesmas configs do `.env` anterior. Os files do repo ficam intactos:

```bash
./reset.sh                # limpa + reinstala (pede confirmação da limpeza)
./reset.sh --yes          # limpa + reinstala direto (p/ scripts/E2E)
./reset.sh --clean-only   # só limpa (uninstall) — setup fica pra depois
```

Sem `.env` no diretório (ambiente já limpo), passe os envs: `STACK=jellyfin
MEDIA_DIR=/x DOWNLOAD_DIR=/y ./reset.sh --yes`.

Primeiro boot: Plex com claim demora alguns minutos. O setup.sh verifica o
claim ao final e avisa se falhou (código expira em ~4 min e o boot precisa
alcançar plex.tv). Se o Plex não claimou, gere um código new em
https://plex.tv/claim e aplique (validade ~4 min):

```bash
curl -X PUT 'http://localhost:32400/:/claim?token=CODIGO_NOVO'
```

Depois que o servidor aparecer em app.plex.tv, remova o claim do .env:

```bash
sed -i '/^PLEX_CLAIM=/d' .env
```

## Acesso (nginx roteia por Host header)

| Serviço | URL | Observação |
|---|---|---|
| Plex | `http://localhost:32400/web` | direto (port publicada) |
| Plex (via nginx) | `http://SEU_IP:32560` | default server — qualquer device da LAN |
| Sonarr | `http://localhost:32560` com `Host: sonarr.localhost` | ou hosts entry abaixo |
| Transmission | `http://localhost:32560` com `Host: transmission.localhost` | RPC em `/transmission/rpc` |
| Seerr | `http://localhost:32560` com `Host: seerr.localhost` | só variante jellyfin — pedidos de mídia |
| Player | `http://localhost:32560` com `Host: player.localhost` | só com `PLAYER=1` — HLS do torrent, sem porta publicada |

Pra abrir Sonarr/Transmission no navegador do próprio host sem plugin, adicione
ao `/etc/hosts` (Linux) ou `C:\Windows\System32\drivers\etc\hosts` (Windows):

```
127.0.0.1 sonarr.localhost transmission.localhost plex.localhost seerr.localhost
```

e acesse `http://sonarr.localhost:32560`, `http://transmission.localhost:32560`.

### Nomes de LAN fora da máquina (`DNS=1`)

Os nomes `.local` das rotas (`plex.SEU-HOST.local`, `sonarr.SEU-HOST.local`, ...) agora são
publicados pelo **hub nervature** — bloco `mdns` do `scripts/events.json`, com a lista de nomes e
o IP do host. O media-stack não sobe mais container `mdns` nem publica mDNS por conta própria;
um `up` do stack não recria publishers concorrentes.

O `.local` só resolve por multicast dentro da LAN. Em cliente que não fala mDNS (celular via VPN,
por exemplo), `plex.SEU-HOST.local` não resolve — aí entra o wildcard. Com `DNS=1` o stack sobe o
serviço `dns` (dnsmasq), que responde **todos** os nomes do domínio com o IP do ingress
(`nginx:80`, que roteia por Host header):

```bash
DNS=1 ./setup.sh --yes        # LAN_DOMAIN default = <hostname>.local
```

Wildcard de propósito: rota nova no nginx não pede mudança nenhuma aqui, e não existe lista de
nomes para sair de sincronia. Variáveis no `.env`: `LAN_DOMAIN` (domínio; `-` desliga), `DNS=1`,
`DNS_TARGET` (IP do ingress; vazio = IP da LAN detectado) e `DNS_PORT` (53).

Quem está **fora da LAN** (VPN) não usa esse resolver. O management entrega aos peers um resolver
sempre no ar, hospedado no peer do servidor OCI (`/opt/netbird`, profile `dns` do compose +
`provision-dns.sh`): ele responde `*.<LAN_DOMAIN>` com o **IP do túnel do ingress** (`100.90.8.83`),
não com o IP da LAN — o nome resolve e conecta sem depender da rota `192.168.1.0/24` nem do
masquerade do peer que roteia a LAN. O `dns` do stack continua servindo as máquinas da LAN (e o
`DNS_TARGET` dele segue sendo o IP da LAN).

A porta é **5353** de propósito: no IP do túnel o próprio cliente do NetBird escuta a 53 (o forwarder
que entrega os nameservers do management), então o resolver da zona fica fora dessa porta. O
`provision-dns.sh` cria/atualiza no management o nameserver custom (`<ip-do-peer-oci>:5353`,
distribution group `All`, match domain `LAN_DOMAIN`) — é ele que mantém os dois lados em sincronia
quando o peer muda de IP.

Cada peer também tem nome próprio, resolvido pelo cliente do NetBird a partir da netmap (sem entrada
no resolver): `<dns_label>.<DNS_PEER_DOMAIN>`, com `DNS_PEER_DOMAIN=internal` — então `ravipc-cachy.internal`,
`2510dpc44g.internal`. Esse domínio tem de ficar **fora** do `LAN_DOMAIN`: a zona da LAN é wildcard para o
ingress, e um nome de peer dentro dela responderia com o IP do ingress em vez do IP do peer.

Depois:

```
http://plex.SEU-HOST.local      # porta 80 do nginx
http://sonarr.SEU-HOST.local
```

Conferindo sem sair da máquina:

```bash
dig +short @192.168.1.12 plex.SEU-HOST.local               # LAN  -> IP do ingress na LAN
dig +short @100.90.68.247 -p 5353 plex.SEU-HOST.local      # VPN  -> IP do túnel do ingress
docker logs dns                                            # cada query respondida
```


## Pós-setup obrigatório (UI)

1. **Plex**: se o setup criou a biblioteca, confira em app.plex.tv que a seção
   'Animes' (TV Shows → /animes) apareceu e escaneou. Se não (plex ainda
   subindo durante o setup), rode `python3 scripts/plex-library.py`.
   O setup também desliga o backup agendado do banco (`ButlerTaskBackupDatabase=0`,
   via `scripts/plex-prefs.py`): em 25/09/2026 o job travou segurando as conexões
   do SQLite e o server ficou mudo por ~20h até o restart. `PLEX_DB_BACKUP=1`
   reativa o task (o risco volta) se quiser os backups do Plex.
2. **Sonarr**: já vem com download client (Transmission), indexer (Nyaa) e os
   4 profiles por source configurados. Basta adicionar as séries — o profile certo
   é aplicado sozinho pelo script de licença BR (onSeriesAdd → AniList).
3. **Transmission**: já vem com proxy dos trackers via VPN (`socks5h://vpn:1080`,
   com alias `warp` pra compatibilidade),
   DHT enabled e cleanup automático (torrent para de semear após 60min ocioso e
   é removido com os data — o Sonarr move a cópia pra biblioteca antes).
4. **Seerr** (jellyfin): já vem linkado com o Jellyfin e o Sonarr
   (`scripts/seerr-setup.py` roda no pós-up). Login = admin do Jellyfin.
   Quem pede série, o Seerr adiciona no Sonarr com o profile default
   ('CR padrão') — o script de licença BR corrige o profile por série no
   onSeriesAdd. A API key (integrações/automações) sai no fim do setup.
   O Discover já vem em **modo anime** (filtro JP + slider 'Anime').

## Seerr (pedidos de mídia — variante jellyfin)

Serviço `seerr` (`seerr/seerr`), route
`http://localhost:32560` com `Host: seerr.localhost`. O wizard de 1º
acesso é automatizado pelo `scripts/seerr-setup.py` no pós-up:

1. aponta o Jellyfin interno (`jellyfin:8096`) e autentica com o admin —
   o 1º login vira o dono/admin do Seerr e o Seerr creates a própria
   API key no Jellyfin;
2. valida a conexão com o Sonarr (`sonarr:8989` + ApiKey do
   `sonarr/config/config.xml`) e adiciona como servidor de séries usando os
   profiles/root folder reais (default: profile `CR padrão`, folder `/animes`;
   séries/anime em modo `standard`, folders flat — igual ao Sonarr do stack);
3. imprime a API key do Seerr pro uso em integrações;
4. **foco em anime** (default on): filtra o Discover por idioma original
   japonês + região JP (`originalLanguage=ja` + `discoverRegion=JP` no
   `/settings/main` — é filtro global do TMDB em todas as routes do Discover),
   desliga as sliders de filme (Popular Movies / Movie Genres / Upcoming
   Movies / Studios — sem Radarr no stack não teria como atender) e o
   Trending (única route do TMDB que NÃO aceita `with_original_language`) e
   creates um slider **"Anime"** (gênero Animation) no topo do Discover;
5. **auto-approve dos pedidos** (default on): `defaultPermissions = 160`
   (`REQUEST|AUTO_APPROVE`) — quem logar já pede e o pedido entra **aprovado
   direto no Sonarr**, sem queue de aprovação no Seerr (usuários comuns
   que já existem também recebem `AUTO_APPROVE`, idempotente).

Busca em **romaji funciona nativamente** (verificado): o TMDB casa títulos
alternativos — "Ore dake Level Up na Ken" acha Solo Leveling, "Kimetsu no
Yaiba" acha Demon Slayer, "Sousou no Frieren" acha Frieren. Nada a configurar.
O filtro de idioma deixa passar JP live-action ocasional nas sliders genéricas
(Popular/Upcoming Series) — o slider "Anime" (gênero Animation) é o estrito.

Idempotente (re-rodar não duplica nada). Overrides por env:
`SEERR_URL`, `SEERR_HOST`, `JELLYFIN_HOSTNAME`/`JELLYFIN_PORT`,
`SONARR_HOSTNAME`/`SONARR_PORT`, `SONARR_PROFILE`,
`SEERR_ANIME_FOCUS` (`0` desliga o foco em anime),
`SEERR_ORIGINAL_LANG` / `SEERR_DISCOVER_REGION` (default `ja`/`JP`),
`SEERR_DEFAULT_PERMISSIONS` (default `160`; `0` não mexe em permissões).
Route alternativa sem nginx: publique a port no compose
(`5055:5055`) e acesse `http://host:5055`.

### Cliente de TV: Litefin (Tizen/webOS) — plugin companion + Discover só de anime

O Litefin não fala com o Seerr direto: usa o plugin **Litefin**
(`MoazSalem/litefin-plugin`, guid `f5c68360-ca47-4648-b47c-3da5f112aa8f`) no
**servidor Jellyfin**, que guarda a URL+API key do Seerr e expõe `Litefin/Seerr/*`.

1. **Plugin**: `LITEFIN_PLUGIN=1 ./setup.sh` já faz tudo com
   `scripts/litefin-plugin-setup.py` (idempotente): lê o manifesto, escolhe a
   versão compatível com o Jellyfin installed, baixa o zip, **confere o md5**,
   extrai em **`<data-dir>/plugins/Litefin/`** — na image linuxserver o data dir
   é `/config/data`, ou seja **`/config/data/plugins/Litefin/`** (em
   `/config/plugins` o Jellyfin ignora, sem log de error) — restarts o Jellyfin
   pela API e grava a config do Seerr. É opt-in porque instala código de
   terceiro. Pra fazer na mão: baixe `Litefin.Plugin_<versão>.zip` do release,
   confira o md5 contra `.../litefin-plugin/release/manifest.json` e extraia no
   path acima, depois reinicie o Jellyfin.
2. **`SeerrUrl` = `http://litefin-seerr`** (alias de network do nginx no compose).
   Esse bloco `server_name litefin-seerr` do `nginx/nginx.conf.jellyfin` delivery
   um **Discover só de anime**: lines de filme/trending/studios/networks vêm
   vazias (o app não renderiza line com 0 itens), séries vêm com `genre=16`
   (Animation) — que junto com `originalLanguage=ja` do Seerr dá anime —,
   "Upcoming Series" vira Animation ordenado por estreia e "Series Genres"
   mostra só Animation.
   O app monta as lines numa ordem **fixa** (recentlyAdded, requests, watchlist,
   trending, movies, genreMovies, upcomingMovies, studios, **series**,
   genreSeries, upcomingSeries, networks) e pula as vazias — então a 1ª line de
   conteúdo anime é a `series` ("Popular Series"): o shim a ordena por **data de
   estreia (animes mais recentes)** pra liderar o Discover, e a `upcomingSeries`
   ("Upcoming Series") fica com os **animes populares** pra não repetir. Os
   títulos das lines são do app (i18n) — o conteúdo é que foi escolhido aqui.
   ⚠️ Precisa ser `http://litefin-seerr`: *"o servidor não encontra o seerr"* é
   o error do app quando a URL do plugin não é alcançável **de dentro do
   container do Jellyfin** (use o name/alias do serviço, não o IP:port do host
   nem a route por Host do nginx).
3. **Dry-run**: `GET /Litefin/Seerr/Status` com token de admin →
   `{"configured":true,"available":true}` (config: `GET/POST /Plugins/{guid}/Configuration`).

## Primeiros episódios primeiro (queue do download)

Quando uma série com vários episódios já lançados é adicionada, o Sonarr dispara os grabs quase
juntos e o cliente de download escolhe a ordem — às vezes o último ep vem primeiro, e quem quer
assistir desde o ep 1 acaba esperando a queue inteira.

O `scripts/sonarr-prioritize-episodes.sh` (Custom Script, event **On Grab**, installed pelo
`sonarr-customize.py`) resolve: a cada grab, um worker em **background com retry** (no instante do
grab a queue do Sonarr ainda não tem o item — leva alguns seconds) lê a queue *daquela série*,
ordena por season/episódio e reescreve as posições na queue do Transmission (`queuePosition`),
dando **prioridade alta de banda** aos primeiros N. Com a queue de downloads do Transmission ligada
(`download-queue-size`), são justamente os primeiros a rodar — e em ordem.

Bônus: torrents que cobrem **vários episódios** (season pack) recebem `sequential_download` — os
pedaços vêm em ordem e o ep 1 fica pronto antes do resto.

**Anime antigo que só existe em pack da season**: o Sonarr não tem download por ep, então o
script marca **file por file dentro do pack** — os primeiros eps ficam com prioridade alta e
o resto vai pra prioridade baixa (baixa depois, em ordem). Todos os files seguem marcados como
*wanted*, então o pack completa normalmente e o Sonarr importa no fim — sem armadilha de download
parcial.

Verificado no e2e com grabs reais:

- episódios soltos: `pos=0 prio=1 E01 | pos=1 prio=1 E02 | pos=2 prio=1 E03 | pos=3 prio=0 E04`
- season pack (12 eps num torrent): `[0] prio=1 E01 | [1] prio=1 E02 | [2..11] prio=-1 E03..E12` + `seq=true`

### Import progressive (assistir o E01 sem esperar o pack)

O Sonarr só importa um torrent quando ele **completa**. Num pack de 12 eps o ep 1 termina de baixar
em minutos, mas só apareceria na biblioteca no fim. O command `progressive-import` do executor resolve:
a cada passada ele olha a queue, pega os files do pack **100% baixados** (`bytesCompleted == length`)
e manda um `ManualImport` (API v3) só dos que ainda não estão na biblioteca — com o `downloadId`
junto, então quando o pack completar o Sonarr entende que aqueles eps já foram importados (não vira
"import falhou" nem re-importa).

Quem dá o ritmo é o hub, não um processo no Sonarr: a atividade `progressive-import-tick` publica
`import.tick` a cada 20 s e o subscriber `progressive-import` (command, teto de 60 s) faz **uma**
passada por tick — cada tick é um container novo, e o estado é a própria queue. O relógio fica
**sempre ativo**: sem pack em voo a passada é ociosa, loga `idle pass` e sai 0 — não pausa, não
retoma. Os eventos do import saem no stdout (`outputs` declarativos) e o hub publica cada um em
`media.imported` com durabilidade, idempotência por `cmd:<sub>:<event_id>:<tópico>:<índice>` e
retry; o command não faz nenhum POST de controle ao hub.

Idempotente: pula episódios que já têm file (`episodeFileId > 0`) — o `filterExistingFiles` do
Sonarr **não** bastou (re-submetia o mesmo ep a cada ciclo). Depois do `ManualImport` a espera pelo
`episodeFileId` é **conjunta**: um GET da série a cada 2 s, com teto `IMPORT_FILE_WAIT`.

Verificado no e2e com o pack real (12 eps, ~1,4 GB por ep): com o pack em ~7% e só o E01 completo,
o E01 foi importado e apareceu na biblioteca, com o pack seguindo normalmente.

⚠️ Dois detalhes honestos:

- O import sai como **cópia** (link count 1) mesmo pedindo `importMode=hardlink` — essa versão do
  Sonarr ignora o campo. É seguro; o espaço extra volta quando o download é limpo.
- Em setups com `copyUsingHardlinks=false` (import por *move* — o padrão de alguns deploys), vale
  ligar `copyUsingHardlinks` pra importar por hardlink: sem espaço extra e sem quebrar o seed.

Envs do command: `IMPORT_PASS_DEADLINE` (45 s: teto de cada passada — se estourar, o próximo tick
continua os packs restantes) e `IMPORT_FILE_WAIT` (20 s: teto da espera conjunta pelo
`episodeFileId`). O intervalo (20 s), o `outputs` e o timeout do subscriber vivem na topologia
(`scripts/events.json`, renderizada por `scripts/events-render.py`); `IMPORT_PROGRESSIVO=0` no
`sonarr-customize.py` não desliga mais nada. Log: cada passada escreve no stderr e o stdout carrega
só o array de eventos; os dois ficam nas tentativas da delivery no hub (`GET /deliveries`).

Ajustes opcionais (env no container do Sonarr): `PRIORIZA_EPS_PRIMEIROS=3` (quantos com prioridade
alta), `PRIORIZA_EPS_BAIXOS=1` (resto com prioridade baixa — útil se a queue do Transmission estiver
desligada), `PRIORIZA_EPS_SEQUENCIAL=0` (não mexer no download sequencial),
`PRIORIZA_EPS_POR_ARQUIVO=0` (não selecionar file por file no pack),
`PRIORIZA_EPS_PRIMEIROS_PACK=2` (quantos files do pack entram na frente),
`PRIORIZA_EPS_TENTATIVAS=24` (tentativas de 5s esperando a queue). `PRIORIZA_EPS=0` no
`sonarr-customize.py` não desliga mais nada: a ação é o command `prioritize-episodes` em
`episode.grabbed`, e quem decide é a topologia (`scripts/events.json`, renderizada por
`scripts/events-render.py`). Log: `sonarr/config/prioritize-episodes.log`.

## Seerr/Seerr na variante Plex (pedidos de mídia com o Plex)

O mesmo serviço da variante jellyfin, agora apontado pro **Plex**:

- `docker-compose.yml`: serviço `seerr` (image `seerr/seerr`, config em `./seerr/config`)
- `nginx/nginx.conf`: route `Host: seerr.localhost` → `seerr:5055`
- no pós-up, o `setup.sh` chama o script com `SEERR_SERVER=plex`

É o **mesmo** `scripts/seerr-setup.py`, só muda o path do media server:

    SEERR_SERVER=plex python3 scripts/seerr-setup.py

1. **Login sem tela e sem PIN**: lê o `PlexOnlineToken` do `Preferences.xml` do Plex do stack (o Plex já
   claimado) e chama `POST /auth/plex` — o admin do Seerr fica vinculado à conta do plex.tv.
   `PLEX_TOKEN=...` força outro token; `PLEX_CONFIG=...` aponta outro `Preferences.xml`.
2. **Servidor**: `POST /settings/plex {ip, port}` (default `plex:32400`; `PLEX_HOSTNAME`/`PLEX_PORT`) — o Seerr
   testa a conexão e grava `machineId`/name sozinho.
3. **Bibliotecas**: `GET /settings/plex/library` → sincroniza todas (ou só `PLEX_LIBRARIES=Name1,Name2`).
4. Igual ao fluxo jellyfin: Sonarr (test + add), foco em anime (`originalLanguage=ja`, slider "Anime"),
   auto-approve (`defaultPermissions` 160) e `POST /settings/initialize`.
5. **Plex Watchlist Sync**: liga `watchlistSyncMovies/Tv` nos usuários com conta Plex vinculada — item new no
   **Watchlist do Plex** vira pedido automático (job `plex-watchlist-sync`). `SEERR_WATCHLIST_SYNC=0` desliga.

⚠️ O passo 2 exige que o Plex **responda requisições autenticadas** (o Seerr chama `GET /` com o token). Se o
request handler do Plex estiver travado (o log do Plex mostra `GET /` com token sem `Completed`, e o contador
`(N live)` crescendo), reinicie o container do Plex e rode o setup de new.

## translator — tradução automática da subtitle (EN→PT-BR)

Serviço **executor técnico** que injeta uma faixa **PT-BR** no próprio .mkv do episódio importado.
Não tem fila nem estado próprios: o control plane mora no **AniDeck** (`translation_jobs` + lease),
que enfileira os arquivos importados, chama o executor por `POST /jobs` e recebe o desfecho por
callback autenticado (`POST /api/v1/events/translation-job` com `X-Translation-Token`). O hub é o
maestro do ciclo de vida: o translator é um **serviço efêmero** (`ephemeral_services`), acordado
sob demanda pelo gate e parado pelo reaper após ~5 min ocioso (`idle_after_seconds=300`);
`restart: "no"` no compose evita religar em loop fora do maestro. O AniDeck publica
`subtitle.status` no hub (`ok`, `skipped`, `deferred`, `failure`, `translating`) para
observabilidade — não há mais subscriber `translator` em `media.imported`.

O executor único roda `scripts/translate-episode.sh` (seleção/validação em
`translator/subtitle_source.py` + Argos `en→pb` + normalizador PT-PT→PT-BR + QA por fala) → mux
com **ffmpeg** e **verificação antes de substituir** (duração, nº de trilhas, nenhuma trilha
original perdida) — se a checagem falhar, o file fica intacto.

**Escolha da fonte e terminais:**

| Situação do file | Ação |
|---|---|
| já tem trilha `por`/`pt`/`pt-BR`/`pob`/`pb` (ou faixa `PT-BR` já gerada) | **pula** `skipped`/`has_pt` (idempotente; faixa `PT-BR` existente conta `ok`) |
| sem fonte traduzível (só imagem, só letreiros/romaji, só forced, sem inglês) | **pula terminal** `skipped`/`no_translatable_subtitle` |
| tem várias `eng`/`und` | pontua título/idioma/default (diálogo vence signs/romaji) e valida prosa inglesa; reprovada tenta a próxima |
| sem embutida válida, mas legenda externa inglesa na pasta | usa a externa (`<stem>.en.srt` etc.), validada pelo mesmo critério |
| original sumiu/trocou durante a tradução (upgrade) | descarta e publica `skipped`/`original_replaced` |
| tem fonte válida e não tem português | **traduz** e injeta a faixa `PT-BR` |

Opt-in, porque o build baixa ~100 MB (ffmpeg estático + modelo Argos) e roda um
smoke test de tradução no próprio build:

    ANIME=1 PTBR_SUBS=1 HUB=1 ./setup.sh

- O serviço mora no overlay `docker-compose.translator.yml`, que o setup só passa com `ANIME=1` e
  `PTBR_SUBS=1` (`COMPOSE_FILE` no `.env`). Vale nos **dois flavors** — antes ele vivia no overlay
  do jellyfin e não existia em stack Plex. Sem o `-f` do overlay, um `docker compose up -d` normal
  não o sobe.
- `PTBR_SUBS=1` exige `ANIME=1` e `HUB=1`: o control plane é o AniDeck e o hub gerencia o ciclo de
  vida efêmero (gate/wake) e recebe `subtitle.status`.
- Estado/log: `docker logs translator` (execução dos jobs/cues); fila, lease, retry/backoff e
  status ficam no AniDeck e no hub. `GET /health` responde `{"status":"ok","busy":bool}`;
  `POST /jobs` recebe um job batch do AniDeck e `POST /cues` atende o live (prioridade sobre o
  batch). Status publicados em `subtitle.status` pelo AniDeck (`ok`, `skipped`, `deferred`,
  `failure`, `translating`): `ok` traz `reason` vazio ou `fallback_lines=N/M`; `skipped` traz
  `has_pt`, `no_translatable_subtitle` ou `original_replaced`; `deferred` traz `no_space` ou
  `retry_wait`; `failure` traz `qa_systemic`, `timeout`, `mux_failed` ou `unexpected`.
- O estado de tradução vive no AniDeck (`translation_jobs`/lease): deduplica por fingerprint,
  `no_space` não conta tentativa de falha e reagenda em 15 min → 1 h → 6 h → 12 h
  (indefinidamente); falha transitória tenta até 3 vezes (1 min e 10 min entre tentativas) e
  depois vira `failure`. O rascunho de extração/QA fica em `/work` (volume nomeado
  `translator_work`); órfãos `.translate.tmp.mkv`/`.translate.src.srt` com mais de 6 h na biblioteca
  e rascunhos com mais de 24 h são limpos no boot e antes de cada job.
- A imagem e o deploy do translator saem **somente** pela pipeline `translator-release` do hub
  (disparo manual: `checkout` → `gates` → `build` local com tag única `translator:trace-<run>` →
  `smoke` com fixture MKV de ponta a ponta → `deploy` com health `http://translator:8080/health`
  exigindo `status=ok` e rollback automático para a imagem anterior em falha). Deploy em produção é
  só via hub, nunca `docker compose up --build` manual; `translator:local` é só dev/local e o
  compose do translator (sem IP fixo, com alias `translator`, `restart: "no"`, callback
  `ANIDECK_CALLBACK_URL` e `TRANSLATION_JOB_TOKEN`, e o volume de rascunho) é sincronizado pelo
  `pipeline-sync-stack.sh`, que também sincroniza `docker-compose.anime.yml` e
  `docker-compose.player.yml` e migra o `.env` do stack: gera `TRANSLATION_JOB_TOKEN` quando
  ausente (preservando o existente) e troca o `PLAYER_TRANSLATOR_URL` legado
  `http://translator:8080` pelo prefixo do AniDeck (`http://anideck:8481/api/v1/translator`).
- Testar o executor sem importar nada: `GET http://127.0.0.1:8080/health` responde
  `{"status":"ok","busy":bool}`; o contrato de execução/callback é coberto por
  `python3 translator/test-executor.py` (`POST /jobs`).
- Nota: a tag ISO não distingue PT-BR de PT-PT — **qualquer `por` conta como "já tem português"**
  e o file é pulado. Se um dia quiser converter PT-PT→PT-BR, dá pra olhar o título da trilha.

### Porteiro de QA (o que decide se a tradução vai pro file)

Avalia só as **falas de diálogo** (prosa); letreiro/typeset/placa/música fica fora e não entra no
total. Cada fala reprovada (vazia, inglês cru, negação perdida, linha < 45% do inglês, marca PT-PT
remanescente ou texto igual ao inglês fora nome próprio curto) mantém a **original em inglês**
naquela fala e o episódio continua: o `ok` sai com `reason=fallback_lines=N/M` quando há fallback
(e vazio quando `N=0`).

Aborto **sistêmico** (`rc=6`, sem alterar o MKV): só quando `0` falas foram traduzidas ou quando
`fallback_lines > QA_ABORT_PCT%` das falas de diálogo **e** `fallback_lines >= 5`
(`QA_ABORT_PCT` default **50**, aceita vírgula decimal). O serviço trata como falha transitória
(retry com backoff; depois `failure`/`qa_systemic`). `QA_FORCE=1` escapa do portão sistêmico e
segue com os fallbacks; `QA_LIMITE_PCT` legado é ignorado. O teste do porteiro é
`python3 translator/test-qa-fallback.py`.

O motor também limpa **tags HTML/source** (`<font ...>`, `<b>`, `<br/>`) e entidades (`&nbsp;`) antes de
traduzir — era o que vazava como `Rudeus Greyrat` / `D i a ry` na saída — e translate **por frase**
(o modelo en→pb engolia o fim de blocos com várias frases: `"Don't fight him? But he's tricking me."`
saía como só `"Mas ele está me enganando."`).

⚠️ O motor é copiado pra image **no build**: em produção, mudanças em `scripts/translate-episode.sh`,
`translator/app.py` ou `translator/subtitle_source.py` chegam só pela pipeline `translator-release`
do hub (checkout → gates → build → smoke → deploy com health e rollback). `docker compose ... build/up`
manual é apenas dev/test local, nunca o caminho de deploy (no e2e local o projeto é `e2e` — sem
`-p e2e` o `up` tenta create container duplicado e falha).

## Player — HLS do torrent, dentro do stack (`PLAYER=1`)

Player que toca o arquivo **enquanto ele baixa**: pega o torrent no Transmission, remuxa o parcial
em HLS com o ffmpeg e serve a UI + os segmentos por HTTP. Ele **não** carrega modelo de tradução —
a legenda ao vivo passa pelo **AniDeck** (`TRANSLATOR_URL=http://anideck:8481/api/v1/translator`),
que acorda o translator efêmero via hub e encaminha o `POST /cues`; o player não declara
`depends_on` do translator e um 503 mantém a legenda original.

Opt-in, e com as exigências que o setup checa **antes** de gravar o `.env`:

    ANIME=1 PTBR_SUBS=1 PLAYER=1 HUB=1 ./setup.sh

| exigência | por quê |
|---|---|
| `ANIME=1` | tradução/player só existem no flavor com o AniDeck (control plane); o setup falha fechado sem ele |
| `PTBR_SUBS=1` | `TRANSLATOR_MODE=http`: o player fala com o AniDeck; sem o translator a legenda fica só em inglês |
| `PLAYER_TOKEN` (16+ chars) | é o único controle de acesso do serviço; o setup **gera** (48 hex) e grava no `.env` quando você não passa, e nunca imprime o valor |

- O serviço mora no overlay `docker-compose.player.yml`, que o setup só passa com `PLAYER=1`
  (`COMPOSE_FILE` no `.env`). O código **não mora neste repo** e o container roda uma **release
  publicada pinada**: `image: ${PLAYER_IMAGE}:${PLAYER_VERSION}` (default
  `ghcr.io/ravileal/liveplay:v0.6.23`; o `v` faz parte da tag — o player publica `vX.Y.Z`; nunca
  `latest`/`:local`). A tag é
  a verdade sobre o que está no ar — o setup repassa o mesmo valor ao container, então
  `GET /api/health` responde `{"ok":true,"version":"v0.6.23","contract":1}` e nomeia a versão que o
  `PLAYER_VERSION` prometeu.
- **Atualizar o player = uma variável.** `PLAYER_VERSION=v0.4.0 ./setup.sh --yes` (ou, com o stack já
  de pé, `PLAYER_VERSION=v0.4.0 docker compose up -d player`). Voltar é a mesma linha com a tag
  antiga: nada é rebuildado. `PLAYER_IMAGE` é o **repositório, sem tag** (a tag é `PLAYER_VERSION`);
  um valor com tag no fim aborta o setup em vez de gerar `img:tag:tag`.
- **Compilar do código em dev** é override, nunca implícito:
  `PLAYER=1 PTBR_SUBS=1 PLAYER_FROM_SOURCE=1 ./setup.sh --yes` soma
  `docker-compose.player.source.yml` ao `COMPOSE_FILE`, que builda `PLAYER_BUILD_CONTEXT`
  (default `../torrent-play-poc`) e marca a imagem como `liveplay:source` (dev-only, fora do
  provision de produção). A tag própria é de
  propósito: um build local **não** pode sombrear `ghcr.io/ravileal/liveplay:<tag>` no host, senão o
  próximo `pull` vira no-op e código de dev responde por uma release. Com `PLAYER_FROM_SOURCE=0`
  (default) o compose nem olha o source tree.
- Antes de culpar a UI, pergunte ao player o que ele fala: `GET http://player:8080/api/health`
  (`docker compose exec nginx wget -qO- http://player:8080/api/health`, ou pela rota com
  `curl -H 'Host: player.localhost' http://127.0.0.1:32560/api/health`). `contract` é a revisão
  inteira da superfície HTTP que o anime-tracker dirige; no repo dele,
  `bash scripts/check-player-contract.sh` compara com `PLAYER_CONTRACT_MIN` e o gate roda essa
  checagem (tolerante a player fora do ar, estrita com `PLAYER_CONTRACT_STRICT=1`).
- **Sem `ports`**: o player não publica nada. O ingress é o nginx do stack, com a rota
  `player.localhost` -> `http://player:8080` (renderizada por `scripts/player-render-conf.py`) e o
  par `player.<LAN_DOMAIN>`/`player.<VPN_DOMAIN>` acrescentado pelo render de LAN. O `.local`
  publicado é responsabilidade do hub nervature (bloco `mdns` do `events.json`).
- Volumes: `${MEDIA_DIR}:/animes:ro` (só leitura), `${DOWNLOAD_DIR}:/downloads` (escrita: o ffmpeg
  remuxa ali) e o volume nomeado `player-hls` em `/tmp/hls` (descartável).
- Com `PLAYER=1` o setup também ajusta o `settings.json` do Transmission:
  `rename-partial-files=false` — o player abre o **parcial** pelo nome final, e o rename só na
  conclusão deixaria o arquivo invisível até o fim do download. Idempotente, como o
  `incomplete-dir-enabled`. Para assistir **durante** o download use também `ANIME_INPLACE=1`
  (sem ele o torrent fica em `/downloads/incomplete/` e só aparece no fim).
- Desligar: `PLAYER=0 ./setup.sh` — o `.env` perde o bloco `PLAYER*` e o `COMPOSE_FILE` deixa de
  passar o overlay; `docker compose up -d --remove-orphans` tira o container.
- Log/saúde: `docker logs player`, e o healthcheck bate em `http://127.0.0.1:8080/api/health`
  (com `python`, não `curl`: a imagem do player é `python:3.12-slim` sem curl).

### O contrato do `/cues` (player → AniDeck → translator)

O player chama o AniDeck; ele registra atividade live, acorda o translator efêmero via hub e
encaminha o request intacto para o `POST /cues` do translator:

    POST http://anideck:8481/api/v1/translator/cues
    {"cues":[{"id":"0","start":"00:00:01.000","end":"00:00:03.500","text":"Hello\nworld"}]}

    200 {"cues":[{"id":"0","start":"00:00:01.000","end":"00:00:03.500","text":"Olá\nmundo"}],
         "model":"argos-en-pt"}

Mesma quantidade e mesma ordem, `id`/`start`/`end` ecoados, `<i>`/`<b>` preservados (só o texto
entre as tags passa pelo modelo), quebras de linha mantidas e a tradução feita **por frase** — a
mesma rotina da legenda. Limites: 500 cues por request e 4 KB por cue (acima disso **413**);
JSON inválido ou sem `cues` **400**; tradução quebrada **502** (`translate_failed`, o player segue
com a legenda original); modelo ainda não carregado/translator indisponível **503**
(`model_not_loaded`, o player mantém a legenda original). O teste do contrato do executor é
`python3 translator/test-cues.py` (stdlib, sem modelo e sem rede: troca só a função de tradução
por um dublê).

Prioridade do live sobre o batch: enquanto há `/cues` ativo, o translator mantém a flag
`.live-active` no diretório de rascunho (renovada por heartbeat e removida no `finally`), e o
`translate-episode.sh` verifica a flag (mtime fresco, default 5 s) antes de cada cue, pausando o
batch até o live terminar. Flag obsoleta de processo morto expira pelo mtime e não trava o batch;
o contrato dessa pausa é coberto por `translator/test-cue-gate.py`, `translator/test-priority.py`
e pelo Caso H de `translator/test-translate-script.sh`.

## Profiles por source (por que existe)

Um anime licenciado pela Disney+ no BR nunca deve fetch release da CR, e
vice-versa. Cada profile bane as fontes erradas com score −10000:

| Profile | Ganha | Perde |
|---|---|---|
| CR padrão (default) | CR +100 | DSNP/AMZ/NF −10000 |
| DSNP | DSNP +100 | CR/AMZ/NF −10000 |
| AMZ | AMZ +100 | CR/DSNP/NF −10000 |
| Genérico | — | (todas 0; p/ anime sem licença BR) |

Scores comuns (todas): Erai-raws +200, ToonsHub +100, WEB-DL +100, 1080p +50,
MultiSub +25; grupos multi-idioma levam bônus (DKB/VARYG/NanDesuKa +100;
Judas +100 só no DSNP). O −10000 do profile **rejeita** de verdade (total fica
negativo, abaixo do minFormatScore 0) — release da source errada nunca entra,
mesmo sem alternativa.

Grupos sem pt-br (Yameii, Tsundere-Raws, BILI/B-Global, English-Sub/Dub) NÃO
pontuam nos profiles — são banidos globalmente pelo Release Profile (abaixo).

A escolha do profile na adição da série é automática (`executor/scripts/license-br.sh` — o
command `license-br` do hub, entregue no tópico `media.added`):
consulta o JustWatch (ofertas de streaming no BR — licença real por país, mais
precisa que o antigo heurístico do AniList) e prioritize Disney+ → Crunchyroll →
Amazon → Netflix (Netflix cai no genérico). Sem match/oferta = profile mantido.
O script também seta `seasonFolder: false` na série (folders flat, sem subpasta
Season) e dispara a busca dos episódios faltantes ~2min depois do add (depois
da política de monitor assentar — só o que ficou monitorado). Requer network
pro apis.justwatch.com de dentro do container (ok por padrão).

O customize também replica o Release Profile **'Subtitle múltipla (MultiSub)
preferida'** — **active como blacklist global** (`enabled: true`, `required:
[]` no sonarr/releaseprofile.json): sem Must Contain (não bloqueia release sem
tag de subtitle), só Must Not Contain: `720p, 480p, Tsundere-Raws, BILI,
Yameii, English Dub, English-Sub, B-Global`. HEVC/x265 ficam de fora de
propósito (DKB/Judas usam). O customize sincroniza enabled/required/ignored em
instalações existentes no re-run.

## Arquitetura / decisões

- **nginx**: port única `32560` (e `80`), upstreams por Host header com
  `resolve 127.0.0.11` (DNS do docker, resolução em runtime — serviço
  desativado = 502, não derruba o nginx). Plex é o `default_server`.
- **VPN**: container `vpn` em modo proxy SOCKS5 interno (`vpn:1080`), sem port publicada. SÓ o
  Transmission usa (trackers via VPN, peers diretos). Remover = tirar o serviço do compose e
  setar `proxy_url: null` no settings.json do Transmission.
- **Qual VPN** (`VPN=` no setup): `gluetun` (default) ou `none` (sem VPN — é o que o harness usa).
  A VPN **não existe no compose base**: ela vem de `docker-compose.vpn-gluetun.yml`, que o setup
  sempre passa. É isso que torna o provedor trocável — e por isso o base sozinho continua válido,
  só sem VPN.
- **A credencial**: `VPN_CONF` (default `vpn/warp.conf`) aponta o arquivo WireGuard que o gluetun
  consome. No caso do WARP ele é gerado uma vez por `scripts/warp-register.py` e guardado fora do
  git (tem chave privada). O diretório `vpn/` entra montado somente leitura e o arquivo é lido por
  `WIREGUARD_CONF_SECRETFILE` — a chave **nunca** vira variável de ambiente. Reinstalar não
  registra de novo (`--force` registra identidade nova).
- **Outro provedor**: ponha o `.conf` dele em `vpn/` e rode `VPN_CONF=vpn/outro.conf ./setup.sh`.
  Nada mais muda: o serviço segue expondo SOCKS5 na 1080 sob o nome `vpn` (com o apelido `warp`),
  então `VPN_PROXY` (default `socks5h://vpn:1080`) não muda.
- **Por que `gluetun` é o default** (medido, os dois com túnel de pé): 79 MB de imagem e 61 MiB
  de RAM ocioso (72 MiB sob carga) contra 1,48 GB e 116 MiB (122 MiB sob carga) do container
  dedicado que ele substituiu, com a mesma banda. **Critério técnico na escolha do provedor**: o
  WARP não faz *port forwarding*, então sem peer entrante o ratio fica limitado; e alguns
  provedores (Proton, por exemplo) só têm P2P nos planos pagos.
- **Transmission 4.1.x**: `proxy_url` é a key real (não existe mais
  `proxy`/`proxy-type`). RPC `session-get` não expõe proxy — ler settings.json.
- **Cleanup de seed**: `on-seed-done.sh` roda via
  `script-torrent-done-seeding` (idle 60min) → `--remove-and-delete`. O import
  do Sonarr copia pro `/animes` antes; o file de `/downloads` sai junto com
  o torrent.
  do daemon pra não envenenar o cache de peers.
- **Seed vs espaço**: se o disco for NTFS, hardlink é impossível e o Sonarr
  com `copyUsingHardlinks=True` duplica bytes. Em NTFS: `Settings > Media
  Management > copyUsingHardlinks = False` (move em vez de copiar; o torrent
  precisa parar de semear pra mover). Em ext4/btrfs o padrão (True) linka e
  não duplica.

## Dicas

- Aliases `.local` na LAN (celular/TV) exigem avahi publicando o hostname e os
  subdomínios (`<serviço>.<hostname>.local` → IP do host) — fora do escopo do
  compose; pra funcionar, adicione `<serviço>.<seu-hostname>.local` aos
  server_names do nginx (nginx/nginx.conf).
- Windows não resolve `.local` nativamente (sem Bonjour): usar o IP/name curto
  ou input no hosts.
- Logs do Transmission: `docker logs transmission`; o cleanup loga em
  `/config/on-seed-done.log`.

## Hub de events — hub de webhooks (validado no e2e)

Serviço próprio (**Rust + SQLite**, sem Postgres/Redis/broker) que **receives events por webhook,
faz fan-out para N subscribers e delivery por webhook**, com **retry configurável por subscriber**,
log de tentativas e **retenção de 30 days** com limpeza automática. O código mora em repo separado
(`~/projects/event-hub`, por default) — aqui mora só a integração.

| peça | o que é |
|---|---|
| `docker-compose.hub.yml` | override **opt-in** com o serviço `hub` (image pinada por digest imutável (`ghcr.io/ravileal/nervature@sha256:c8543eab…`), SQLite em `./hub-data`) |
| route `hub.localhost` | em `nginx/nginx.conf` e `nginx/nginx.conf.jellyfin`, com **upstream por variável** (`set $hub_upstream hub:8095`): com `HUB=0` a route devolve 502 em vez de o nginx não subir |
| `scripts/events.json` (bloco `translator`) | opt-in: com o serviço `translator` no flavor, o render injeta `ephemeral_services` (namespace, `target_url`, `gate_port`, idle 300 s, wake 60 s, health `/health`) — o hub acorda o executor sob demanda e o para ocioso |
| `scripts/events.json` | **a config do fluxo de events num file só**: seção `topics` (tópicos + subscribers) e `producers` (routes de input + mapa de fields do `POST /ingest`) — o provisioner applies essa table |

### Como ligar/desligar (opt-in idempotente)

    HUB=1 ./setup.sh     # puxa a image publicada do hub (GHCR) e applies o override
    HUB=0 ./setup.sh     # volta ao stack sem o hub

Com `HUB=0` não há ação de event nenhuma (license-br, prioritize-episodes, progressive-import e
refresh da biblioteca são todos do hub; o translator efêmero também depende dele), e o flavor
`jellyfin` não roda sem hub (o setup implica `HUB=1`).

- Ajustes por env: `HUB_VERSION` (tag de release exata do hub quando setada explicitamente; o default é o digest imutável da build publicada em `setup.sh`, nunca `latest`/`:local` implícito), `HUB_IMAGE` (override completo; para dev local
  explícito `HUB_IMAGE=nervature:local` builda do fonte em `HUB_DIR`), `HUB_PULL_POLICY` (`missing`
  para digest/tag imutável de versão, `always` para tag mutável), `HUB_DIR`
  (default `$HOME/projects/event-hub`), `HUB_DATA` (default `./hub-data`), `HUB_OTEL_SAMPLE`
  (razão do sampler OTel, default `0.01`; spans ficam no SQLite do hub e são lidos em
  `/trace/<trace_id>/spans` e `/trace/<trace_id>/wide` com `x-mesh-token`).
- **Nenhuma port publicada**: o acesso é pelo nginx (`Host: hub.localhost`) e o consumo entre containers
  é pelo name `hub:8095`.
- Endpoints: `POST /events/{topic}`, `POST /topics`, `POST /topics/{t}/subscribers`,
  `GET /deliveries?status=`, `POST /deliveries/{id}/retry`, `GET /metrics`, `GET /health`.

### Dashboard dos pontos de conexão (`GET /`)

O hub serve uma página única (HTML embutido no binário, sem build de front) com **todos os
pontos de conexão** — cada tópico e cada subscriber — e o estado de cada destino **medido na hora
do pedido**, não inferido do histórico:

    http://hub.localhost:32560/        # na máquina (porta publicada do nginx do prod)
    http://hub.ravipc-cachy.local/     # celular (LAN_DOMAIN): porta 80 do mesmo nginx

- **webhook**: probe HTTP na raiz da origem do `url` (o serviço, não o endpoint), timeout de 3 s,
  todos em paralelo e sem seguir redirect. Resposta de qualquer status = **online** — 404/405 também
  provam que tem alguém escutando; erro de conexão/timeout = **offline**. O probe roda **dentro da
  rede do Docker**: o navegador não resolve `translator`/`sonarr`.
- **command**: não há destino de rede para sondar; o estado vem da **última delivery**
  (`delivered` / `queued` / falha) e a linha mostra o erro quando existe.
- Subscriber aposentado (`active = 0`) aparece esmaecido e **não é sondado**.
- Cada tópico mostra também **quando entrou o último evento** — se o Sonarr parar de publicar, isso
  aparece aqui antes de qualquer falha de entrega.
- O JSON que alimenta a página é `GET /status` (mesma rota, útil para `curl` e monitoração).
- A página se atualiza a cada 10 s (pausa quando a aba está em segundo plano).

### Resultado medido no e2e (Sonarr real → hub → 2 subscribers)

> Medição histórica da época em que o `translator` ainda era um subscriber webhook de
> `media.imported`. Hoje ele é executor efêmero acionado pelo AniDeck; o mecanismo de retry do hub
> medido abaixo continua o mesmo para qualquer subscriber webhook.

| passo | medição |
|---|---|
| hook do Sonarr (Download, com o env que ele passa) | `http=202`; 1 event → **2 deliveries** |
| retry por subscriber | `translator` tomou **HTTP 404** (endpoint ainda não existia) e foi retentado → **entregue na 4ª tentativa** |
| failure permanente | o outro subscriber (consumidor de test) morreu em 3 tentativas → `failure_permanente` |
| reenvio manual | `POST /deliveries/{id}/retry` nas duas mortas → **4/4 entregue** |
| sobrevive a restart | `/metrics` manteve 2 events / 4 deliveries / 16 tentativas após recriar o container |
| delivery em voo + `kill -9` | boot loga `1 deliveries presas em 'em_delivery' devolvidas para 'pendente'` → a delivery é **refeita e concluída** |
| RAM do serviço | **~2,2 MB** (1 container, SQLite + cache em memória) |

### Delivery por command (container descartável)

Um subscriber pode ser `tipo=command` em vez de webhook: em vez de POSTar num URL, o hub **creates um
container descartável** da image do executor, roda o command com o event no ambiente, espera com
timeout, **lê stdout+stderr** e **remove o container**. `exit 0` = entregue; senão entra no retry do
subscriber (mesmo backoff, mesmo `/deliveries`).

    docker build -t hub-executor:local executor/    # python + node: a image NAO carrega script
    # subscriber: {"tipo":"command","command":"<name-do-script>","timeout_ms":60000}

A image do executor **não leva command nenhum**: o hub monta `$HUB_SCRIPTS_DIR` (default
`./executor/scripts`, gravado no `.env` pelo setup) read-only em `/scripts` no container
descartável. Plugar um command é escrever um arquivo nesse diretório — sem rebuild, sem restart;
o hub loga o diretório no boot e o `setup.sh` aborta o deploy se ele não existir ou estiver vazio.

- O command receives `EVENT_HUB_EVENT` (JSON), `EVENT_HUB_EVENT_ID` e `EVENT_HUB_ATTEMPT`;
  o stdout/stderr vira `tentativas.output` (truncado) e o exit code vira `codigo_output` — os dois no
  `GET /deliveries`.
- **A allowlist é o diretório montado** (`HUB_SCRIPTS_DIR` → `/scripts`): só roda o que existe ali
  (name do file, sem extensão). Command unknown sai com 64. Um script novo entra na entrega
  seguinte, sem imagem nova.
- Medido: **0 MB parado**, **0,42s** de startup e ~16 MB durante a execução (o container morre depois).
- O hub precisa do `docker.sock` (já no `docker-compose.hub.yml`). Para o command alcançar os
  serviços do stack, defina `HUB_EXECUTOR_NETWORK` com o name **real** da network (ex.: `e2e_media_net`) —
  o name curto do compose não vale na API do Docker (default `media_net`).
- O command receives o que estiver no **ambiente do hub** (`--executor-env`): `SONARR_URL` e
  `TRANSMISSION_URL` (default `http://sonarr:8989` e `http://transmission:9091/transmission/rpc` no
  `docker-compose.hub.yml`) e os segredos `SONARR_API_KEY`, `TRANSMISSION_USER`,
  `TRANSMISSION_PASS`. **A key do Sonarr não entra no repo**: exporte `SONARR_API_KEY=...` no host
  antes de subir (ou ponha no `.env`) — `TRANSMISSION_USER`/`TRANSMISSION_PASS` são opcionais
  (vazios = sem auth). Variável missing no hub vira só um warning no log, sem derrubar a delivery.
- No e2e: `event_id=2` → **3 consumidores de 2 tipos** (`executor-echo` entregue, `codigo=0`, saída
  capturada; dois consumidores de teste por webhook — medição da época em que o `translator` ainda
  era um deles).

### Arquitetura de events (quem publica / quem consome)

- **O Sonarr não tem script**: ele manda o payload **nativo** por uma notification Webhook nativa para
  `POST /ingest?origem=sonarr` e o hub roteia por `eventType`. Tópicos: `media.imported` (Download/Upgrade),
  `episode.grabbed` (Grab), `media.added` (SeriesAdd), `series.removed` (SeriesDelete),
  `file.removed` (EpisodeFileDelete), `file.renamed` (Rename) e `subtitle.status`
  (publicado pelo AniDeck depois do callback do translator, para observabilidade; sem subscriber
  estático).
- **A topologia mora em `scripts/events.json`** (seção `topics`) e o **hub applies no boot**
  (reconcile **aditivo**: creates o que falta, updates o que divergiu, **nunca remove** — um typo no
  file não pode apagar subscriber). Se o file citar tópico que não existe na seção `topics`,
  o hub **recusa subir**: melhor não subir do que subir cego. O tópico
  precisa existir **antes** — ingest de tópico missing devolve **404** e o
  event se perde (o producer é fire-and-forget).
- **O path direto sai quando o hub entra:** com `HUB=1` as notifications diretas são removidas e
  nenhum script mora no container do Sonarr — quem delivery é o hub, com um subscriber
  por ação (`progressive-import` em `import.tick`, relógio sempre ativo a cada 20 s;
  `license-br` em `media.added`; `prioritize-episodes` em `episode.grabbed`). A tradução não é
  mais um subscriber de `media.imported`: o AniDeck enfileira o job no seu control plane. Sem hub
  (`HUB=0`) essas ações simplesmente não existem (o repo não tem mais a fonte delas), e o flavor
  `jellyfin` **exige** `HUB=1` (o setup implica).
- **E2E:** `scripts/e2e-events.sh` POSTA o payload nativo do Sonarr no `/ingest`, um por tipo de event, e confere o tópico
  de cada um, a delivery pelo hub e a ausência do path direto.

**Pegadinhas (reproduzidas):** a delivery é **at-least-once** — o consumidor deve deduplicar por
`X-Event-Hub-Event`; consumidor que só fala **GET** não pode assinar tópico;
**não keep o path direto e o hub ativos ao mesmo tempo** (a ação roda duas vezes);
e `docker compose up` no e2e exige **`-p e2e`**.

## Anime (anime-tracker) — o ciclo fechado dentro do stack (`ANIME=1`)

O stack de anime (repo `anime-tracker`) fecha o ciclo pelo **mesmo hub**: ele publica
`download.queued`, o command `transmission-add` do executor adiciona o torrent, o Transmission
avisa quando o torrent termina, a **api do anime (um service deste stack)** importa o arquivo e
publica `media.imported` — que o hub entrega ao `jellyfin-refresh`/`plex-refresh`. O próprio
AniDeck enfileira o job de tradução no control plane (`translation_jobs`) e publica
`subtitle.status`; o translator é o executor efêmero acionado via hub. Tudo isso é opt-in:
`ANIME=1`.

| peça | o que é |
|---|---|
| `transmission/on-torrent-done.sh` | hook do slot `script-torrent-done`: POST `{"event":"torrent-done","hash","name","dir"}` em `$HUB_INGEST_URL` (default `http://hub:8095/ingest?origem=transmission`) com `curl --max-time 10` e **2 retries de 2 s**; log em `/config/on-torrent-done.log` |
| `docker-compose.anime.yml` | o hook (`:ro` em `/config/on-torrent-done.sh` + `HUB_INGEST_URL` no `transmission`) **e** o service `anime-tracker`: imagem do checkout do repo, `DB_PATH` em `./anime-data`, `${MEDIA_DIR}:/animes`, `${DOWNLOAD_DIR}:/downloads`, healthcheck por `fetch`. Sem porta publicada |
| `scripts/events.json` (bloco `anime`) | tópicos `download.queued` (subscriber `transmission-add`), `download.completed` com o subscriber webhook `anime-tracker-api` → `http://anime-tracker:8481/api/v1/events/download.completed`, `download.progress` (retrato de progresso; **sem subscriber no repo** — quem declarar aqui liga a amostragem) e `download.progress.tick` (subscriber `anime-download-progress`), + producer `transmission` (route `torrent-done`) e a atividade `download-progress-tick` (15 s) |
| `scripts/events-render.py --anime` | funde o bloco `anime` no `events.json` renderizado; **sem a flag o bloco é descartado** e o render fica byte a byte igual ao de antes. O subscriber da api só sobrevive com `--with anime-tracker` (o render tira subscriber cujo serviço não existe no deploy) |
| `nginx/nginx.conf[.jellyfin]` | rota `Host: anime.localhost` (e `anime.<LAN_DOMAIN>`) → `anime-tracker:8481`. Sem o container a rota dá 502 e o resto do nginx sobe normal (resolver em runtime) |
| `setup.sh` (`ANIME`) | aplica o override, passa `--anime --with anime-tracker` ao render, liga o slot no `settings.json`, cria `./anime-data` e builda/puxa a imagem do tracker **antes** do `up` |

**Download in-place (`ANIME_INPLACE`, default `1` com `ANIME=1`):** o evento
`download.queued` carrega o `dir` da série, então o `transmission-add` grava o torrent **direto
na pasta final da biblioteca** (`<MEDIA_DIR>/<Série>/`) e o Transmission fica com
`incomplete-dir-enabled: false` — nada é movido na conclusão (o `rename-partial-files` mantém o
`.part` fora do scrape). Plex/Jellyfin só escaneiam o episódio quando o torrent termina. Como o
payload **é** o arquivo da biblioteca, a remoção usa `delete-local-data: false`
(`transmission-remove` e o gate de linha cancelada do `transmission-add`): remover o torrent não
apaga o arquivo. Com `ANIME_INPLACE=0` o fluxo volta ao antigo (`/downloads/incomplete` →
move para a biblioteca); no fluxo com Sonarr o default é `0`.

O fluxo completo, do lado do hub:

```
anime-tracker --POST /events/download.queued--> hub --command--> transmission-add
     (torrent entra no Transmission) ... termina ...
Transmission --/config/on-torrent-done.sh--> POST /ingest?origem=transmission
     --producer transmission/torrent-done--> tópico download.completed
     --webhook--> api do anime (roda o importer, enfileira translation_jobs e publica media.imported)
     --webhook/command--> jellyfin-refresh
     api do anime --gate do hub--> translator efêmero (POST /jobs) --callback--> api (subtitle.status)
```

**Progresso enquanto baixa** (opcional, ligado por consumo): a atividade `download-progress-tick`
publica um tick a cada 15 s em `download.progress.tick`, o command `anime-download-progress` pergunta
o retrato ao Transmission e devolve o dado ao hub em `download.progress` (delivery + stream). O
command **só faz isso se o tópico de saída tiver consumidor** — subscriber `active` declarado ou uma
conexão SSE viva ali; sem ninguém ele sai 0 sem consultar o cliente e sem gravar event. Para o
anime-tracker consumir, declare o webhook dele no `download.progress` (ou abra
`GET /stream?topic=download.progress`); contrato do payload em `anime-tracker/docs/contracts.md`.

**Filtro do retrato:** o sampler não devolve a fila do Transmission inteira — seleciona o torrent do
anime pelo **label** que o `transmission-add` escreve, pelo **diretório** de download *ou* pelo
**hash** que a fila do anime-tracker declara em voo (`ANIME_API_URL`), e só o que está em andamento
(falta de bytes com status `1..4`). O terceiro critério cobre o torrent que já estava no cliente antes
do `transmission-add` (add manual, linha de um deploy anterior): ele não tem label nem o diretório do
anime e, sem o hash, sumiria do retrato mesmo baixando — a página então mostra "Sem confirmação do
cliente". O `transmission-add` também carimba o label num torrent que encontra já presente, para a
invariante valer sem depender da fila. As duas variáveis de label/diretório são as mesmas dos dois
commands (`ANIME_DOWNLOAD_LABEL`, `ANIME_DOWNLOAD_DIR`, default `anime-tracker` e
`/downloads/anime`, caminho **dentro** dos containers) e chegam ao executor pelo `--executor-env` do
`docker-compose.hub.yml`: override vai no `.env`, nunca no script. Variável vazia desliga o critério
correspondente — um diretório vazio não vira "casa com tudo". O diretório casa ele mesmo ou um
caminho **dentro** dele: `/downloads/anime-alt` não é filho de `/downloads/anime` e não entra no
retrato (regra em `executor/scripts/lib/anime-filter.jq`, coberta por `executor/tests/anime-filter.test.sh`).

### O serviço `anime-tracker`

Uma imagem, um processo, **um ingress**: o build da api embute o bundle web em `/web` e o próprio
node serve `/` — não há segundo servidor, e por isso a rota entra pelo nginx em vez de publicar
porta (o stack já tem o ingress; uma porta a mais seria a mesma coisa por fora).

| variável do container | de onde vem |
|---|---|
| `API_PORT` / `API_HOST` / `WEB_DIST` | fixos (8481 / 0.0.0.0 / `/web`) |
| `DB_PATH` | fixo `/data/anime-tracker.db`; o bind é `ANIME_DATA` (default `./anime-data`) |
| `LIBRARY_PATH` / `DOWNLOADS_PATH` | `${MEDIA_DIR}` e `${DOWNLOAD_DIR}` (os mesmos dois paths que plex/sonarr/transmission montam — o `dir` do payload tem que resolver dentro do container) |
| `HUB_URL` | `http://hub:8095` (a api publica em `POST /events/<tópico>` e sonda `/health`) |
| `TRANSMISSION_URL` | o mesmo `TRANSMISSION_URL` do `.env` (`http://transmission:9091/transmission/rpc`, ou `vpn:9091` no modo netns) |
| `TRANSMISSION_USER` / `TRANSMISSION_PASS` | as mesmas chaves do hub (vazias = RPC sem auth, o default do `settings.template.json`) |
| `IMPORT_MODE` | `ANIME_IMPORT_MODE`, default `copy` — `/downloads` e `/animes` são dois mounts, então hardlink cross-device falha |
| `LOG_LEVEL` | `info` (lit do `ANIME_LOG_LEVEL` no ambiente) |
| `HUB_SUBSCRIBER_SECRET` | vazio: **HMAC desligado**. O hub só assina quando o subscriber declara `secret` no `events.json`; preencher a variável sem isso gera 401 |

- **Imagem:** `ANIME_IMAGE` (default de produção: digest imutável
  `ghcr.io/ravileal/anideck-api@sha256:244a12697ed1529e87824f08d2e7dc11fb0b5a39bd1688742d1f10a4d8f78774`).
  Com `/` é referência de registro e o setup faz `pull`; sem `/` é tag local e o setup faz
  `docker compose build` com o contexto em `ANIME_DIR` — build local é dev-only explícito
  (override `ANIME_IMAGE` com tag local); o compose exige `ANIME_IMAGE` sem fallback silencioso e
  `:latest` é rejeitado no preflight. O código do tracker não mora neste repo, mesmo padrão do
  `HUB_DIR`/`HUB_IMAGE`. **Faltando o checkout**, o setup o clona de
  `ANIME_REPO` (`https://github.com/ravileal/anime-tracker.git`, `--depth 1 --branch main`, num
  `.cloning` temporário que só vira `ANIME_DIR` no fim); com checkout existente ele só faz `fetch
  origin` e **avisa** quando o local está atrás do `origin/main` — nunca reset nem checkout, porque
  é o checkout de trabalho do dono e pode ter commit não publicado. A receita é o
  **`apps/api/Dockerfile` do próprio repo do tracker** (`dockerfile: apps/api/Dockerfile`,
  compilado a partir da raiz do contexto): o mesmo arquivo que o
  `infra/sandbox/docker-compose.yml` usa, então a imagem que roda aqui e a que o E2E do anime
  exercita saem das mesmas instruções.
- **Pins de produção:** o provision declarativo (`provision.yaml`) e os defaults do setup usam
  versão exata ou digest imutável; `:latest`/`:local` são rejeitados no provision de produção
  (aceitos só como override dev explícito). `translator:local` é dev-only local com
  `pull_policy: missing` (sem `translator:latest`/registry); `ffmpeg-tools:local` e
  `hub-executor:local` são imagens locais documentadas (never published; `hub-executor:trace-95538a3`
  preservada); `wg-mock`/`liveplay:source` pertencem só aos overlays de teste/dev.
- **Pipelines de release:** inputs do run chegam como `EVENT_HUB_INPUT_PIPELINE_RELEASE_*`
  (lidos pelo helper `executor/scripts/lib/release-inputs.sh`); checkout/build validam ref/commit
  pinados e o build injeta versão/labels OCI. A cadeia publish → smoke → promote → deploy → prune
  carrega os artefatos pelo `EVENT_HUB_ARTIFACT` (`image_artifact`/`smoke_artifact`); pré-release
  só emite tag exata e promote `skipped`, nunca move `latest`. `anideck-release`/`liveplay-release`
  têm estágio `deploy` por artefato remoto/digest com health/verify e rollback do `deploy.sh`;
  `translator-release` é local e manual (`checkout` → `gates`/`gate-translator.sh` → `build`
  `translator/Dockerfile` com tag única `translator:trace-<run>` → `smoke` perfil `translator` com
  fixture MKV e evento `ok` → `deploy` com artefato local sem pull, health `status=ok` e rollback
  → `local-prune` depois do deploy),
  sem publish/promote/tag/prune de imagens no registry;
  depois do `prune` verde, `anideck-release`/`liveplay-release`/`nervature-release` rodam o stage
  `local-prune` (`executor/scripts/pipeline-prune-local.sh`) no daemon local: `docker builder prune -af`
  e `docker image prune -f --filter until=24h` (a janela de 24h preserva a imagem de rollback recente).
  O stage nunca usa `image prune -a`, `system prune` ou `rmi`, então bases, imagens em uso e stacks
  vizinhos ficam intactos, e as tags protegidas (`hub-executor:local`, `hub-executor:trace-95538a3`,
  `ffmpeg-tools:local`, `translator:latest`) nunca são alvo. Flags no env `release` e no stage:
  `PIPELINE_LOCAL_PRUNE` (mestra, default `1`; `0` desliga tudo), `PIPELINE_LOCAL_PRUNE_BUILD_CACHE`,
  `PIPELINE_LOCAL_PRUNE_DANGLING`, `PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL` (`24h`), `PIPELINE_DOCKER` e
  `PIPELINE_NAME`; falha de limpeza vira warning e nunca derruba o release verde (saída
  `pruned`/`disabled`/`noop`/`partial`, exit 0; configuração inválida sai 64 sem chamar o Docker);
  a checagem de versão do health gate aceita prefixo `v` equivalente em ambos os lados
  (`v0.6.18` == `0.6.18`, para o artefato sem prefixo e o `PLAYER_VERSION` com prefixo do
  player), mantendo a mensagem de divergência com os valores originais;
  pacotes fazem `checkout → gates → build → publish → prune` (prune de pacotes fail-closed sem
  referências não vazias). O prune de imagens só considera referência em uso por tag quando é a
  tag nua ou o ref exato do pacote (`$REPO:$tag`); a mesma tag em outro repositório não bloqueia,
  e referência por digest continua bloqueando. O executor traz `ffmpeg`/`ffprobe` estáticos para o smoke do liveplay
  e o smoke do AniDeck sobe um sidecar de hub fake (sem relaxar `status/db/hub=ok`). O smoke do
  liveplay gera um fixture de 40 s (`PIPELINE_SMOKE_FIXTURE_SECONDS`, default 40) e roda o
  container com `HLS_THROTTLE_AHEAD=2`, alinhado ao mínimo de 2 segmentos do HLS, para o throttle
  pausar o ffmpeg depois que o smoke já tem os segmentos exigidos. Smoke e
  compatibilidade sondam o container alvo por `docker exec` (curl/node/python3/wget dentro do
  container, nunca curl no loopback do executor em `media_net`), com cleanup e falha fechada.
  O estágio `gates` (`executor/scripts/pipeline-gates.sh`) suporta o layout do liveplay: sem
  `package.json` raiz não roda `pnpm install` e instala só `packages/player-ui` via npm; o
  container de gates traz `sqlite3 python3 python3-pytest python3-pysubs2 jq curl git ffmpeg` e identidade git
  fixa não-secreta para os testes.
- **Compatibilidade hub × manifesto (F1.6):** estágio `compat` da `nervature-release` (antes do
  `promote`) roda a matriz fixa `{hub prod, latest, candidato} × {manifest develop, prod}` por
  digest pinado; `latest × develop` vermelho bloqueia a promoção de `latest` (`promote` recusa a
  evidência). Dono = pipeline de release do hub; gatilho = release explícita ou comando do
  operador, sem rotina automática/cron/Actions; manifest prod só por cópia/fixture read-only.
- **Sync media-stack:** a pipeline `media-stack` roda no environment `anime2`
  (`default_environment: "anime2"`), com `STACK_DIR=/opt/stacks/anime2` e o `REPO_URL` do
  manifesto; o stage `sync` declara `data_dir: "/opt/stacks/anime2"`, que o hub monta em
  `/data` no executor e exporta em `EVENT_HUB_DATA_DIR` — o `pipeline-sync-stack.sh` usa
  `STACK_DIR_FS="${EVENT_HUB_DATA_DIR:-$STACK_DIR}"` como path de escrita no container
  (scripts, Dockerfile/runner, compose, `.env`, `events.json`) e mantém `STACK_DIR` como path
  host no export/restart/bind do sibling; o environment `anime2` mapeia
  `HUB_DEPLOY_ANIME2_STACK_DIR=/opt/stacks/anime2`, `HUB_DEPLOY_ANIME2_DATA_DIR=/data/hub-data`
  e `HUB_DEPLOY_STATE_DIR=/data/.hub-deploy` para o `hub-deploy`. O
  `pipeline-sync-stack.sh` deriva `EXPECT_IMAGE` do `.env` (`HUB_IMAGE`) ou env, valida ref
  imutável (ref guard) e deriva `HUB_EXPECT_VERSION` antes do restart; sem ref imutável falha
  fechado sem reiniciar o hub. O sync de produção exporta `HUB_DEPLOY_FORCE_SWAP=1` para o
  restart: o hub é recriado mesmo quando a imagem é a mesma, para carregar o `events.json` e os
  scripts novos (o no-op por imagem igual só vale fora do sync).
- **Self-deploy do hub:** release pela pipeline `nervature-release` e deploy do hub por
  `hub-deploy.sh` (gate → snapshot → apply, snapshot com sha256 e rollback 12/13);
  `pipeline-restart-hub.sh` não é caminho de produção. A fase vem de `EVENT_HUB_STAGE`/
  `HUB_DEPLOY_PHASE`, a instância de `HUB_DEPLOY_INSTANCE` (default `anime2`), o ref esperado do
  artefato promovido e `HUB_DEPLOY_EXPECT_VERSION` derivado do input/artefato; contrato completo
  em `executor/README.md`.
- **Banco:** bind em `./anime-data`, criado pelo setup como o usuário do host (uid 1000) e escrito
  pelo `node` do container (uid 1000) — volume nomeado nasceria root-owned e o api não abriria o
  SQLite. `ANIME_DATA` pode ser absoluto.
- **Healthcheck:** `node -e "fetch('http://127.0.0.1:8481/health')"` — a imagem slim não tem curl.
  `/health` responde 200 mesmo com o hub fora (`{"status":"ok","db":"ok","hub":"down"}`), então o
  check atesta "a api atende"; quem reporta o hub é o próprio JSON.

### Pacotes das distros assinados (`gh-pages`)

A pipeline `nervature-packages-release` (`scripts/events.json`: checkout → gates → build →
publish → prune) publica pacotes e índices assinados para APT, RPM, APK e pacman. O build
compila os binários estáticos musl (`x86_64-unknown-linux-musl`) e usa os mesmos 3 no tarball e
nos 4 pacotes (rodam em Alpine musl e em Debian/Fedora/Arch; glibc dinâmico falhou no smoke
`alpine:3.20` do 1.15.0). Os segredos viajam só por ambiente do hub/stages, nunca no
repo/argv/log: `PIPELINE_PACKAGE_GPG_KEY_B64`,
`PIPELINE_PACKAGE_GPG_PASSPHRASE`, `PIPELINE_PACKAGE_APK_KEY_B64` e
`PIPELINE_PACKAGE_APK_PASSPHRASE`; o `docker-compose.hub.yml` repassa as quatro ao ambiente do hub
(sem `--executor-env`), o `setup.sh` preserva/grava no `.env` e mascara `<oculto>` no dump, e só
`build`/`publish`/`prune` de `nervature-packages-release` as declaram.

- As chaves públicas versionadas ficam em `keys/` (`keys/nervature-<keyid>.asc` e
  `keys/nervature-apk-<16hex>.rsa.pub`, append-only); o `gh-pages` tem `apt/`, `rpm/`, `apk/` e
  `pacman/` assinados (`InRelease`/`Release.gpg`, `repomd.xml.asc`, `APKINDEX.tar.gz` RSA/SHA1,
  `nervature.db.tar.gz.sig`/`.files.tar.gz.sig` e cópias regulares `.db`/`.files`/`.db.sig`/`.files.sig`,
  sem symlinks para Git/raw não devolver o texto do target) e `SHA256SUMS` cobrindo chaves e assinaturas. O
  layout APK é `apk/x86_64/` no estável e `apk/prerelease/<versão>/x86_64/` no prerelease; o
  pacote usa o nome canônico `<pkgname>-<pkgver>.apk` derivado do `.PKGINFO` do APK gerado pelo
  nfpm (`nervature_<pkgver>_x86_64.apk`), que é o nome buscado pelo cliente Alpine, e o APK plano
  legado é removido na promoção estável.
- Instalação sempre assinada: APT com `signed-by=`, RPM com `gpgcheck=1`/`repo_gpgcheck=1`, APK
  com a pública em `/etc/apk/keys/` e pacman com `pacman-key --lsign-key` e
  `SigLevel = Required DatabaseOptional`; o smoke nunca relaxa a verificação de assinatura. O
  publish e o prune fazem smoke pós-push instalando os quatro formatos pela URL do repositório em
  container limpo e fazem rollback `--force-with-lease` ao commit anterior em qualquer falha. A
  URL do smoke é a raw pinada no commit empurrado (`raw.githubusercontent.com/<owner>/<repo>/<commit>`),
  derivada de `PIPELINE_PACKAGE_URL_BASE` por `pkg_raw_base_at_commit`, nunca a branch mutável
  `gh-pages` (que pode servir cache velho de CDN).
- **Rotação de chaves:** gere o par novo, publique a pública nova ao lado da antiga em `keys/`,
  atualize `nfpm.yaml` (nome literal da chave APK)/fingerprints/clientes e só remova a antiga
  quando não houver mais artefato/índice assinado por ela.
- O executor precisa de `libarchive-tools` (`bsdtar`), `binutils` (`ar`), `gnupg` e `openssl` além
  do `nfpm`/índices; após mudar `executor/Dockerfile`, faça o rebuild do `hub-executor:local` antes
  do deploy (nunca reconstrua/retague `hub-executor:trace-95538a3`). A carga das chaves no `.env`
  do hub de produção e o deploy real só com ok explícito do operador.

### Como ligar/desligar (opt-in idempotente)

    ANIME=1 HUB=1 ./setup.sh    # liga: override + service + tópicos/subscriber no events.json + slot no settings.json
    ANIME=0 ./setup.sh          # desliga: sem override, sem service, sem chave nova no .env

- `ANIME` é lido do ambiente, senão do `.env` anterior, default `0`; fica gravado no `.env` junto de
  `HUB`. **Exige `HUB=1`**: o hook publica `download.completed` no hub e o importer do
  tracker é o subscriber — sem hub não existe fluxo, só containers de pé. O setup **falha** (exit 1)
  se `ANIME=1` vier sem `HUB=1`, em vez de subir com a fiação morta.
- `ANIME=1` é um **flavor**, não um enfeite: o tracker faz busca, fila e import por conta própria, e
  os dois serviços que vivem do fluxo de série saem do projeto — `sonarr` e `seerr` ficam com
  `profiles: ["series"]` no próprio override, então nem são listados pelo `compose config`/`ps`.
  Configs e dados dos dois **não são tocados**. Para rodar os dois junto do tracker:
  `docker compose --profile series up -d` (escape hatch explícito, sem mexer no base).
- Com `ANIME=1` o `events.json` renderizado sai com `--without sonarr`: `license-br`,
  `prioritize-episodes` e `progressive-import` **não** entram (o serviço não existe no deploy), e o
  setup pula a espera/customize do Sonarr e a leitura da `SONARR_API_KEY`.
- Com `ANIME=1` o setup faz `sed` **idempotente** em `transmission/config/settings.json`, tanto no
  arquivo recém-gerado do template quanto no que **já existia** (o setup só reescreve esse arquivo no
  primeiro run): `"script-torrent-done-enabled": true` e
  `"script-torrent-done-filename": "/config/on-torrent-done.sh"`, e confere `jq -e .` no fim.
- O slot `script-torrent-done` é o **mesmo mecanismo** do `on-seed-done.sh` (que fica no campo
  `script-torrent-done-seeding-*`) — não há segundo hook.
- `ANIME=1` **só** grava as cinco chaves do serviço no `.env` (`ANIME_IMAGE`, `ANIME_DIR`,
  `ANIME_REPO`, `ANIME_DATA`, `ANIME_IMPORT_MODE`) quando a flag está ligada — é o que faz um
  `docker compose up -d` sem o setup continuar sabendo de onde vem a imagem e onde ficam os dados.
  As cinco são relidas do `.env` na rodada seguinte, então mudar de hexa não é preciso: re-rodar o
  setup com `ANIME=1` reproduz o mesmo `.env` e o mesmo compose.
- **Ao desligar**, os dois campos do `settings.json` continuam como o `ANIME=1` deixou (o setup não
  escreve nada com `ANIME=0`, por contrato): se quiser o slot off, volte os dois para `false`/`""` e
  reinicie o Transmission. O override, o service e as cinco chaves do `.env` saem junto com o
  `ANIME=0`; o diretório `./anime-data` **fica** (é o banco do tracker, como o `./hub-data` e os
  configs dos apps) e o `docker compose up` do setup remove o container órfão
  (`--remove-orphans`).
- `ANIME=1` muda o serviço `transmission` (env + volume) e cria o `anime-tracker`, então o
  `docker compose up` do setup **recria** o transmission (que relê o `settings.json`) e sobe o
  tracker; o build da imagem acontece antes, ali mesmo, para falhar cedo se o `ANIME_DIR` estiver
  errado.

### Verificação sem tocar no prod (sandbox)

O hook é testável isolado contra o hub do sandbox — qualquer imagem com bash serve (sem curl ele cai
num cliente HTTP `/dev/tcp`, mesmo contrato):

    docker run --rm --network anime-sandbox-net \
      -v "$PWD/transmission/on-torrent-done.sh:/hook.sh:ro" \
      -e HUB_INGEST_URL='http://anime-sandbox-hub:8095/ingest?origem=transmission' \
      -e TR_TORRENT_HASH=deadbeef -e TR_TORRENT_NAME=t52probe -e TR_TORRENT_DIR=/downloads \
      bash:5 bash /hook.sh

Exit `0` e o evento entra no tópico `download.completed` com `info_hash=deadbeef`. Falha de rede
(porta fechada) sai com **exit 1** depois das 3 tentativas, com o motivo no log.

Pegadinhas: o hub é **at-least-once** e o Transmission pode reexecutar o hook — o script não guarda
estado, então rodar de novo só republica o mesmo evento (o consumidor deduplica por `hash`); e o log
é **append**, nunca truncado.

### E2E do flavor (`scripts/e2e-tc.mjs`)

O caminho `ANIME=1` tem lane própria, isolada como a jornada (projeto, portas e subnet próprios,
mídia em `/tmp/e2e-<id>/` — nada toca o stack vivo) e com o **ciclo de vida nas mãos do
Testcontainers**: `scripts/e2e-tc.mjs` copia o HEAD para `/tmp/e2e-<id>/stack`, roda o setup em duas
fases (`--no-up` para as configs, `--up-external` para o pós-up, sem subir nada), sobe o stack com
`DockerComposeEnvironment` nos mesmos compose files que o flavor grava no `.env`, espera nginx + hub
+ api e derruba no `finally` — inclusive quando uma checagem falha ou o processo leva SIGINT. A
bateria de checagens (33 asserts: os 32 de sempre mais o ingress pelo nome, mesmas mensagens) mora em
`scripts/e2e-anime-checks.sh` e recebe o
stack por env; `scripts/e2e-anime.sh` ficou como atalho que delega.

    node scripts/e2e-tc.mjs                  # RUN 1 deploy do zero, RUN 2 re-run, RUN 3 estado, RUN 4 fluxo
    E2E_KEEP=1 node scripts/e2e-tc.mjs       # preserva o stack para inspeção
    node scripts/e2e-tc.mjs --down           # derruba o que sobrou de um run morto
    E2E_TC_STOP_AFTER_BOOT=anime-tracker node scripts/e2e-tc.mjs   # prova o teardown no caminho de falha

- **Dono do ciclo de vida:** `setup.sh --up-external` faz imagens + pós-up e **não** roda
  `docker compose up`; quem sobe e desce é o driver. `--no-up` continua sendo "só configs".
- **Estado por execução:** `/tmp/e2e-<id>` existe só durante o run (o id entra no projeto, no
  prefixo dos containers e na subnet); a biblioteca e os downloads da execução vivem nele, então
  duas rodadas seguidas não compartilham banco nem arquivo.
- **RUN 3 (estado):** `sonarr`/`seerr` ausentes do modelo do compose **e** sem container; o mesmo par
  volta com `--profile series`; `anime-tracker`/`hub`/`transmission`/`nginx`/media server de pé;
  `anime.localhost` → 200 e `sonarr.localhost`/`seerr.localhost` → 502; `events.json` com os tópicos
  `download.*` e sem os commands do Sonarr; slot `script-torrent-done` no `settings.json`; hub com
  `download.completed`; `./anime-data/anime-tracker.db` criado.
- **RUN 4 (fluxo real):** um MKV de 2 s (vídeo + áudio + legenda EN) é construído com `ffmpeg` e
  vira torrent com infohash estável; a série entra com `autoDownload=false` (com o default o POST
  dispara busca no indexer e o stack **baixa um release real** — medido: 582 MB no meio de uma
  rodada); a release é seedada no SQLite do tracker (não há endpoint de criação); então
  `POST /api/v1/queue` → `download.queued` → command `transmission-add` (delivery `delivered`,
  exit 0) → re-add do `.torrent` sobre os bytes já em `/downloads` faz o Transmission verificar a
  100% e disparar o hook → `download.completed` no hub → importer → arquivo na biblioteca (sha
  igual ao da fixture) → `media.imported` **daquele path** → delivery `delivered` ao refresh do
  media server.
- **Não cobre** os internos do tracker (busca no indexer, parsing de release, matching contra o
  AniList): isso é o E2E do próprio repo `anime-tracker` (`scripts/e2e-sandbox.sh`), que roda a
  mesma imagem. Aqui o objeto é a fiação do stack — o que o sandbox não tem.
- **CI:** o job `e2e-anime` do workflow só roda com a repository variable `ANIME_IMAGE` apontando
  para uma imagem publicada do tracker (`ghcr.io/<owner>/anime-tracker:<tag>`); sem ela o job fica
  **skipped** e visível como tal — o checkout do tracker não tem remote, então não há como buildar
  a imagem no runner.

### Journey watch — o clique até o cue traduzido (`scripts/journey-watch.mjs`)

Os E2E acima provam a **fiação de cada salto**; nenhum prova a **jornada**: que clicar em
`▶ Assistir` ainda termina num vídeo tocando com legenda em PT-BR. Este driver faz isso num navegador
real e para no primeiro elo quebrado, com o nome dele:

    HOP 3/7 player-abre ....... ok 412ms · player montado · readyState 4 · 1920x1080
    JOURNEY FAIL hop 6 (legenda-ptbr): cue em inglês, sem tradução pt-BR ("Huh? | Take care of…")
    JOURNEY PASS 7/7 · 6.5s de ponta a ponta

Salto a salto: série aberta → `/playback` respondeu com `playerUrl` → player montou e o `<video>`
tem metadata → `currentTime` avançou → faixa de legenda listada → o cue na tela está em português
(faixa `Português (auto)` **e** texto — o rótulo sozinho não serve, ele existe mesmo com o
translator fora) → o hub registrou `subtitle.status` para o arquivo **nesta execução**
(`GET /trace?path=`, aceitando só carimbo ≥ `JOURNEY_RUN_STARTED_AT`). Exit 0 só com 7/7; qualquer
falha sai ≠0 e nomeia o hop.

O hop 7 é o único que olha para fora do navegador, e o `/trace` responde "o que já aconteceu com
este arquivo", não "o que aconteceu agora": num hub reaproveitado o `subtitle.status` do run anterior
está lá, e aceitá-lo fecharia a jornada sem tradução nenhuma. Por isso a correlação é a **janela
desta execução** (o instante em que ela subiu, passado em `JOURNEY_RUN_STARTED_AT`): evento mais
antigo reprova com o carimbo dele na mensagem; sem a janela o hop falha em vez de adivinhar.

O script **não sobe stack**: recebe `JOURNEY_BASE_URL`, `JOURNEY_SERIES_ID`, `JOURNEY_HUB_URL`,
`JOURNEY_RUN_STARTED_AT` e `STACK_DIR` por ambiente e não sabe quem orquestra
(Testcontainers/`DockerComposeEnvironment` é quem garante o isolamento por execução).
`STACK_DIR=/opt/stacks/plex` é recusado com `JOURNEY FAIL: refusing to drive prod` e exit 2, salvo
`JOURNEY_ALLOW_PROD=1`.

Atalho sem node/playwright no host (não é a via oficial):

    docker compose -f docker-compose.yml -f docker-compose.journey.yml --profile journey run --rm journey
    # translated stack quente: JOURNEY_BASE_URL, JOURNEY_SERIES_ID, JOURNEY_EPISODE=S04E01,
    # JOURNEY_RUN_STARTED_AT="$(date -u +%FT%TZ)" — sem a janela o hop 7 reprova de propósito

Navegador: `JOURNEY_BROWSER=auto` (default) mede o que cada engine da imagem decodifica antes do
primeiro hop e usa o que serve para o vídeo. Medido na `playwright:v1.56.0-noble`: o **chromium não
decodifica H.264/AAC** (`avc1.42E01E=não mp4a.40.2=não`; a jornada para no hop 3 com
`readyState 0`), o **firefox decodifica por MSE** (`avc1=mse mp4a=mse`) e o hop 4 passa com
`currentTime` avançando. O workflow fixa `JOURNEY_BROWSER=firefox` (mesma imagem, mesmos bits) e deixa
o `auto` para máquinas onde exista um canal `chrome`.

Outra pegadinha medida: o player guarda os fragmentos traduzidos em `/tmp/hls` — para treinar a
falha do translator, limpe esse diretório antes da rodada, senão o cache responde no lugar dele.

#### Stack isolada por execução (`scripts/journey-run.mjs`)

O caminho oficial sobe a stack sozinho, com `DockerComposeEnvironment` (pacote `testcontainers`), e
derruba no fim — nada fica residente. Precisa de node e python3 **só no host que orquestra** (o
`events.json` é renderizado pelo mesmo `scripts/events-render.py` do setup); o navegador continua
rodando na imagem do Playwright, dentro da rede do stack:

    npm ci --prefix scripts/journey-lib     # uma vez: fixa o testcontainers
    node scripts/journey-run.mjs            # fresh: sobe, prova os 7 hops, derruba

Cada execução cria `/tmp/journey-<id>/` com `stack/` (cópia dos compose files do flavor anime),
`media/`, `downloads/`, `hub-data/` e `anime-data/` — biblioteca, SQLite, dados do hub e downloads
moram todos ali, e o projeto do compose (`journey-<id>`), o `NAME_PREFIX` (`journey-<id>-`), as
portas do nginx e a sub-rede são próprios. É por isso que o run é isolado: o banco do tracker nasce
vazio (`series=0 episodes=0 files=0 queue=0`), a série do fixture carrega o id do run no título e no
nome do arquivo, e nenhum item de um run anterior pode aparecer.

O `fresh` também prepara o estado que o clique precisa, porque um banco recém-criado não tem série:
semeia uma série + episódio + fila e gera o vídeo (H.264/AAC com UMA faixa de legenda em inglês) com
o ffmpeg da imagem do translator, sob `/tmp/journey-<id>/media` — nunca `/mnt/hdd`. O arquivo entra
pela rota real da api (`POST /api/v1/library/scan`) e o `media.imported` é publicado no hub como o
importer faria; o AniDeck enfileira a tradução, o translator do próprio run traduz esse arquivo e
o AniDeck publica `subtitle.status`, que é o que o hop 7 correlaciona. Consequência a saber: no run isolado os hops 5/6 observam a faixa
`Português (PT-BR)` **embutida** (traduzida neste run), não a rendição ao vivo `Português (auto)`;
essa continua sendo exercitada pelo driver e foi provada na stack real.

Loop local (segundos, com o estado preservado):

    node scripts/journey-run.mjs --keep   # sobe, prova, DEIXA a stack de pé
    node scripts/journey-run.mjs --reuse  # só os hops, contra a stack que ficou de pé
    node scripts/journey-run.mjs --down   # derruba a stack do --keep (containers + volumes + dir)

O `--reuse` reanuncia o arquivo do fixture no hub do run antes dos hops: o hub reaproveitado já tem o
`subtitle.status` do run anterior, e hop 7 só aceita evento **desta** execução. Duas lanes na mesma
máquina (o runner hospeda vários jobs) separam também o ponteiro com
`JOURNEY_STATE_FILE=/tmp/journey-<lane>.json` — sem isso a lane B reaproveita a stack da lane A.

A prova de que a janela do hop 7 não é decorativa: `JOURNEY_INJECT_STALE=1` num `--reuse` **não**
reanuncia o fixture, então o hub fica só com o evento do run anterior e a jornada falha no hop 7
citando a idade do carimbo; um `--reuse` normal logo depois volta a 7/7.

#### Dívidas fechadas nesta rodada

- **hop 7 correlacionado com a execução:** `JOURNEY_RUN_STARTED_AT` e só `subtitle.status` com carimbo
  ≥ o boot do run; evento mais antigo reprova nomeando a idade, e sem a janela o hop falha em vez de
  adivinhar.
- **ponteiro de estado por lane:** `JOURNEY_STATE_FILE` — duas lanes na mesma máquina não
  reaproveitam a stack uma da outra.
- **navegador que decodifica:** `JOURNEY_BROWSER=auto` mede H.264/AAC em cada engine e, no firefox,
  `network.dns.forceResolve` aponta o ingress por IP sem editar `/etc/hosts`.
- **ingress provado pelo nome:** o E2E ganhou o 33º assert (`scripts/e2e-ingress-probe.sh`), que pede
  `anime.localhost` por nome no host e `http://nginx` na rede do run.

#### Casos negativos — a jornada denuncia a falha certa (`scripts/journey-cases.mjs`)

O run feliz prova que o clique chega ao cue traduzido; ele não prova que a jornada **falha** quando um
elo cai. Cada caso sobe uma stack isolada (o mesmo `DockerComposeEnvironment` do `--fresh`), injeta
uma falha só, roda os mesmos sete hops e assere três coisas: exit code 1, o hop que quebrou e um
trecho da mensagem que nomeia a causa — mais o que veio antes dele (os hops anteriores têm de passar)
e nada depois:

| caso              | falha injetada                                        | espera                                          |
| ----------------- | ----------------------------------------------------- | ----------------------------------------------- |
| `translator-down` | translator parado antes do import                     | `hop 6 (legenda-ptbr)` · cue em inglês          |
| `player-down`     | player parado com o modal abrindo                     | `hop 3 (player-abre)` · stream do player 502    |
| `hub-down`        | hub parado depois da tradução                         | `hop 7` · `GET /trace` sem resposta, 1-6 ok     |
| `no-subtitle`     | fixture sem faixa `eng`                               | `hop 5 (legenda-existe)` · sem faixa de origem  |

    node scripts/journey-cases.mjs                 # os quatro, uma stack por caso
    node scripts/journey-cases.mjs --case hub-down # um caso (repetível)
    node scripts/journey-cases.mjs --list          # o que cada um prova

Duas escolhas que o teste não esconde: `player-down` não pode ser injetado antes da página — sem
player no boot a fileira não pinta `▶ Assistir` e a falha seria no hop 1, outro elo. O driver então
estaciona a run depois do hop 1 (`JOURNEY_PAUSE_AFTER`), derruba o player e só então libera o clique:
a resposta de playback da fileira já está em cache (30 s, por mtime), o modal abre e encontra um
player que não serve o stream. E o hop 5, quando o player está vivo e o menu vem vazio, diz que o
arquivo **não tem faixa de origem** em vez de "nenhuma faixa" — os hops 3 e 4 já provaram o player.
O teardown é `finally`: containers, volumes e o diretório do run saem mesmo quando a asserção falha,
e o caso confere o resíduo antes de se dizer verde.

#### Antes do push, com o uid do runner (`scripts/ci-local.sh` + pre-push)

O runner do GitHub roda como **uid 1001**; aqui o checkout é **1000**. Os defeitos que mais custaram
rodada vermelha (bind do SQLite sem permissão, cache ilegível na cópia do stack) só aparecem nessa
diferença. Por isso a jornada roda **como o uid do runner**, e o push só sai depois disso:

    scripts/install-hooks.sh          # uma vez por clone: liga o pre-push versionado
    scripts/ci-local.sh journey       # manual: jornada como uid 1001 (~30 s)
    scripts/ci-local.sh cases         # manual: os casos negativos como uid 1001 (~5 min)
    scripts/ci-local.sh anime         # manual: e2e-anime com a imagem publicada
    scripts/ci-local.sh all           # os três
    SKIP_CI_LOCAL=1 git push          # escape explícito para wip/docs

Se o uid 1001 não existir na máquina, o script recusa com a linha de comando para criar um
equivalente (`sudo useradd -u 1001 -M -s /bin/bash ci`) — o runner tem esse usuário, você não.

O `--reuse` **preserva o estado entre runs** de propósito (é o loop rápido): o banco, o cache do
player e as entregas do hub continuam lá. Para provar isolamento, rode sem `--reuse`.

`STACK_DIR=/opt/stacks/plex` é recusado com `JOURNEY FAIL: refusing to drive prod` e exit 2 antes de
criar qualquer coisa; `JOURNEY_ALLOW_PROD=1` é o override explícito. `STACK_DIR` aponta para o
checkout de onde saem os compose files (default: este repo), e o navegador recebe `STACK_DIR=/work`
(a cópia do run), então a guarda do driver concorda com a do orquestrador.

Recorte de serviços: o run sobe só o que a jornada atravessa — `nginx`, `hub`, `anime-tracker`,
`player`, `translator` e `transmission` (`JOURNEY_SERVICES`, em `scripts/journey-lib/env.mjs`). O
Plex do flavor fica de fora: medido, ele custa ~265 MiB de RAM, +4 MB de `/config` e 564 MB de
imagem, e não é tocado por hop nenhum (o boot, que só espera nginx e hub, não muda: ~8 s nos dois
casos). `JOURNEY_ALL_SERVICES=1` sobe o flavor inteiro para remedir — é opt-in, nunca o default.

No CI, a lane `journey` (`.github/workflows/e2e.yml`) roda esse mesmo `--fresh` em `ubuntu-latest`
com o recorte e `--down` no fim mesmo em falha. Ela não depende de `vars.ANIME_IMAGE`: o fonte do
tracker e do player não está neste repo, então o passo de imagens puxa os pacotes privados do GHCR
(`ghcr.io/ravileal/anime-tracker-api`, `ghcr.io/ravileal/liveplay`) com o secret `GHCR_TOKEN`
(read:packages) e constrói do checkout o que é local (`translator`, `hub-executor`). Sem o secret o
job falha no preâmbulo com a mensagem do que falta — não fica skipped.

Notas medidas: o hub não publica porta, então a espera dele roda `curl` **dentro** do container
(`Wait.forSuccessfulCommand`) — `Wait.forHttp` só enxerga porta publicada; a espera do nginx é
`GET /health` com `Host: anime.localhost`, ou seja, ela só resolve quando o ingress está roteando
para um tracker vivo. Navegador e ingress: os browsers mandam `*.localhost` para loopback antes do
DNS, então o chromium usa `--host-resolver-rules` e o firefox `network.dns.forceResolve` com o IP do
nginx (`JOURNEY_EDGE_IP`, preenchido pelo orquestrador).

## Flavor headless (`STACK=headless`)

O flavor sem media server: **anime-tracker + hub + transmission + player + translator + nginx** e
nada mais. Não sobe Plex, Jellyfin, Sonarr nem Seerr — os quatro nomes de media server vão para o
profile `media` do compose (`docker-compose.headless.yml`), e o `up` sem `--profile media` não os
cria (nem o `ps` os lista). O base continua sendo o `docker-compose.yml` (o do plex), porque é ele
que define transmission/nginx; o Jellyfin entra no overlay por `extends` do
`docker-compose.jellyfin.yml` — assim o profile cobre os quatro nomes com uma definição só, sem uma
segunda cópia que envelheceria em silêncio.

    STACK=headless HUB=1 ANIME=1 ./setup.sh

- `ANIME=1` e `HUB=1` são **implicados** pelo flavor (como o `HUB=1` do jellyfin): sem media server
  a única biblioteca do deploy é a do anime-tracker — é o importer dele que publica
  `media.imported`, e é dali que o player lê. Transmission + nginx sem tracker seriam um cliente de
  torrent sem UI nem import.
- O setup **pula toda a seção de media server**: sem `PLEX_CLAIM`, sem senha de admin do Jellyfin,
  sem provisioning do Plex, sem wizard do Jellyfin, sem `seerr-setup.py` e sem a verificação de
  claim. O que sobra de pós-up é o `translator` (com `PTBR_SUBS=1`), executor efêmero acionado
  pelo AniDeck via gate do hub.
- O `events.json` renderizado sai **sem os commands de media server**: `jellyfin-refresh` e
  `plex-refresh` caem porque o serviço que eles precisam não existe (`--stack headless` no
  `scripts/events-render.py`), e `license-br`/`prioritize-episodes`/`progressive-import` caem junto
  com o Sonarr. Ficam `transmission-add`, `transmission-remove`, `transmission-select-files` e
  `anime-download-progress`, além dos webhooks do tracker.
- O conf do nginx sai com o `default_server` **movido para o bloco do anime-tracker**
  (`scripts/headless-render-conf.py`): no conf base o default é o Plex, que aqui não existe — o
  IP:porta sem Host cairia num `plex:32400` que nunca resolve (502). Com o movimento, o primeiro
  acesso por IP cai na UI do tracker.
- Escape hatch: `docker compose --profile media up -d` traz Plex + Jellyfin + Sonarr + Seerr de
  volta (mesmos configs e volumes, nada apagado). O resumo do setup diz, em uma linha, que o deploy
  não tem media server.
- Trocar um deploy **já existente** para headless remove os containers de media server que estavam
  de pé: o `--remove-orphans` do compose não toca num service que só está desabilitado por
  `profiles` (ele conhece o service, apenas não o habilita), então o setup roda
  `docker compose --profile media rm -sf plex jellyfin sonarr seerr` — idempotente, e sem container
  não há o que remover. A porta publicada do media server (ex.: 8098 do Jellyfin) é liberada junto.

## Instância secundária e a rede `ingress` (alias automático)

O nginx de **produção** serve `anime2.localhost` (e `anime2.<LAN_DOMAIN>`/`anime2.<VPN_DOMAIN>`)
com `proxy_pass http://anime2-tracker:8481` na rede docker externa `ingress`. Esse nome só resolve
se o tracker da instância secundária estiver nessa rede **com o alias `anime2-tracker`**.

O setup faz isso sozinho quando o deploy é uma instância secundária — `NAME_PREFIX` não vazio e
`ANIME=1`:

- depois do `up`, ele lê os aliases que o container já tem na rede e, se o alias pedido não está lá,
  reconecta o `anime-tracker` à `ingress` com o alias `<prefixo sem hífen>-tracker` (`anime2-` →
  `anime2-tracker`) e o `nginx` da instância com `<prefixo>-nginx`;
- é idempotente por **estado**: na segunda rodada o alias já está lá e nada é tocado; um container
  recriado pelo `up` perde a conexão e o próximo setup a refaz;
- a rede `ingress` é criada pelo próprio setup (passo 7, idempotente), antes do `up`;
- não há mais `docker network connect --alias ...` digitado à mão.

O command `deploy` faz a mesma dança depois do próprio `up -d --no-deps`: com
`INGRESS_TRACKER_ALIAS` definido, confere os aliases na rede (`INGRESS_NETWORK`, default
`ingress`) e reconecta só se faltarem. Sem isso, um container recriado pelo deploy perde o alias
e o proxy da instância responde 502 até o próximo setup ou deploy.

**Por que não um overlay do compose:** anexar o service a uma rede pelo compose leva junto o alias
do **nome do service** — o container ficaria com `anime-tracker` na `ingress`, e o nginx de produção
(que está nas duas redes) passaria a resolver `anime-tracker` para o tracker da *instância*: o
`anime.localhost` do prod responderia 200 com o banco errado, sem nenhum erro visível. O
`docker network connect --alias` publica só o alias pedido.

No prod (`NAME_PREFIX` vazio) nada acontece: nenhum alias, nenhuma conexão nova, o compose intocado.
Os aliases publicados ficam no `.env` (`INGRESS_TRACKER_ALIAS`/`INGRESS_NGINX_ALIAS`, vazios no
prod), para o operador ver o que o setup publicou.
