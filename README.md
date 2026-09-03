# Media Stack reproduzível

Plex + Sonarr + Transmission + nginx (reverse proxy) + WARP (proxy p/ trackers),
numa rede docker `media_net`.

## Requisitos

- Linux com Docker Engine + plugin compose (`docker compose version`) + curl
- Disco com espaço pra mídia (recomendado ext4 — NTFS não suporta hardlink e
  o Sonarr duplica arquivo em vez de linkar; se for NTFS, veja nota no fim)
- Portas livres: 80, 32400, 32560 (80 dá pra trocar no compose)

## Setup

```bash
./setup.sh
```

O script:
- detecta PUID/PGID do seu usuário (id -u / id -g) e a subnet da sua LAN
  (whitelist RPC do Transmission)
- pergunta onde ficam a **biblioteca de mídia** (vira `/animes` no Plex/Sonarr),
  os **downloads de torrent** (viram `/downloads`) e o **PLEX_CLAIM**
  (opcional — só pra servidor novo; código em https://plex.tv/claim, expira
  em ~4 min)
- gera `.env` e `transmission/config/settings.json`
- sobe o stack (`docker compose up -d`) e configura o Sonarr via API:
  download client Transmission (host `transmission`, categoria `tv-sonarr`) e
  indexer Nyaa (categoria anime) — testa as duas conexões

Variações: `./setup.sh --yes` (aceita tudo, 1 comando não-interativo),
`./setup.sh --no-up` (só gera as configs; suba depois com
`docker compose up -d` e configure o Sonarr pela UI).

Único passo manual: criar a biblioteca no Plex (UI em http://localhost:32400/web
ou app.plex.tv) — seção tipo **TV Shows** apontando pra `/animes`. A API do
Plex recusa criar seção (HTTP 400), então não dá pra automatizar com segurança.

Primeiro boot: Plex com claim demora alguns minutos. Se usou claim, remova
depois que o servidor aparecer em app.plex.tv:

```bash
sed -i '/^PLEX_CLAIM=/d' .env
```

## Acesso (nginx roteia por Host header)

| Serviço | URL | Observação |
|---|---|---|
| Plex | `http://localhost:32400/web` | direto (porta publicada) |
| Plex (via nginx) | `http://SEU_IP:32560` | default server — qualquer device da LAN |
| Sonarr | `http://localhost:32560` com `Host: sonarr.localhost` | ou hosts entry abaixo |
| Transmission | `http://localhost:32560` com `Host: transmission.localhost` | RPC em `/transmission/rpc` |

Pra abrir Sonarr/Transmission no navegador do próprio host sem plugin, adicione
ao `/etc/hosts` (Linux) ou `C:\Windows\System32\drivers\etc\hosts` (Windows):

```
127.0.0.1 sonarr.localhost transmission.localhost plex.localhost
```

e acesse `http://sonarr.localhost:32560`, `http://transmission.localhost:32560`.

## Pós-setup obrigatório (UI)

1. **Plex**: login, criar biblioteca TV Shows apontando pra `/animes`
   (pastas por série em romaji, ex: `/animes/Bleach/`). Tipo da seção TEM que
   ser TV Shows (`type=2`) — seção tipo Movies trata cada episódio como filme.
2. **Sonarr**: `Settings > Download Clients` → Transmission, host `transmission`,
   porta `9091`, usuário/senha `transmission`/`transmission`; `Test` tem que dar
   verde. Adicionar indexer (ex: Nyaa) e as séries.
3. **Transmission**: já vem com proxy dos trackers via WARP (`socks5h://warp:1080`),
   DHT ligado e cleanup automático (torrent para de semear após 60min ocioso e
   é removido com os dados — o Sonarr move a cópia pra biblioteca antes).

## Arquitetura / decisões

- **nginx**: porta única `32560` (e `80`), upstreams por Host header com
  `resolver 127.0.0.11` (DNS do docker, resolução em runtime — serviço
  desativado = 502, não derruba o nginx). Plex é o `default_server`.
- **WARP**: container `caomingjun/warp` em modo proxy SOCKS5 interno
  (`warp:1080`), sem porta publicada. SÓ o Transmission usa (trackers via WARP,
  peers diretos). Remover = tirar o serviço do compose e setar
  `proxy_url: null` no settings.json do Transmission.
- **Transmission 4.1.x**: `proxy_url` é a chave real (não existe mais
  `proxy`/`proxy-type`). RPC `session-get` não expõe proxy — ler settings.json.
- **Cleanup de seed**: `on-seed-done.sh` roda via
  `script-torrent-done-seeding` (idle 60min) → `--remove-and-delete`. O import
  do Sonarr copia pro `/animes` antes; o arquivo de `/downloads` sai junto com
  o torrent. `10-wait-warp.sh` (custom-cont-init.d) espera o WARP subir antes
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
- Windows não resolve `.local` nativamente (sem Bonjour): usar o IP/nome curto
  ou entrada no hosts.
- Logs do Transmission: `docker logs transmission`; o cleanup loga em
  `/config/on-seed-done.log`.
