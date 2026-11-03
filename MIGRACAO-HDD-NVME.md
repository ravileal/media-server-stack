# Migração da biblioteca: HDD -> nvme0n1p5

Runbook de uma vez só (não é passo de setup). O `setup.sh` já pergunta `MEDIA_DIR` e
`DOWNLOAD_DIR`, entao o destino novo entra nas mesmas variáveis que o resto do repo usa.

## Números medidos (31/10/2026, preflight real)

| item | valor |
|---|---|
| biblioteca (HDD `Video/Plex/Anime`) | 197 arquivos, 174 GiB (182.667.903.616 bytes) |
| torrents (`Downloads/torrents`) | 491 MiB |
| destino `/mnt/games` (nvme0n1p5, NTFS/ntfs3) | 128 GiB livres **antes** da expansão |
| livre na nvme0n1 (entre p5 e p8) | 212 GiB ainda nao alocados em p5 |
| após expansão | p5 = 620 GiB, ~340 GiB livres |

Antes da expansão o preflight **falha** de propósito (falta ~46 GiB). É o gate: só
prossegue quando o número fechar.

## Por que não mexe em banco

Plex (`section_locations.root_path = /animes`) e Sonarr (`RootFolders.Path = /animes/`)
guardam o caminho **do container**. Trocando só o bind no host, os apps nao percebem
nada: mesma biblioteca, mesmo caminho interno.

## Passos

```bash
cd ~/projects/media-stack

# 1. expansão terminou? (p5 deve ter ~620 GiB e o Free Space entre p5/p8 sumido)
parted /dev/nvme0n1 unit GiB print free   # precisa de root
df -h /mnt/games

# 2. preflight (só leitura; não escreve nada no destino além de criar a pasta)
scripts/migrate-media.sh --check

# 3. copiar (~174 GiB; resumível, rode de novo se cair)
scripts/migrate-media.sh --copy

# 4. verificar: segunda passada do rsync + contagem/bytes dos dois lados
scripts/migrate-media.sh --verify
#    CHECKSUM=1 scripts/migrate-media.sh --verify  -> checksum completo (lê 174 GiB de novo)

# 5. apontar prod para o destino e recriar os containers
RESTART=1 scripts/migrate-media.sh --apply
```

O `--apply` faz backup de `.env` e `docker-compose.yml` (sufixo `.bak-<timestamp>`), troca
os caminhos fixos do compose de prod por `${MEDIA_DIR}` / `${DOWNLOAD_DIR}`, grava as duas
variáveis no `.env` e prova o render com `docker compose config` (o `source:` do bind tem
que ser o destino novo).

## Pós-checagem (o que conta como "está funcionando")

1. `docker compose ps` em `/opt/stacks/plex`: plex, sonarr, transmission, nginx `Up`.
2. Plex: abrir um anime e tocar um ep (toca = o bind resolveu).
3. Sonarr: System > Status mostra o free space do volume novo (~340 GiB, nao 128).
4. Transmission: torrent ativo continua no `/downloads` novo (seed idle 60 min limpa).

## Resultado executado (31/10/2026, prod)

| passo | medido |
|---|---|
| `--copy` | 197 arquivos / 182.667.903.616 bytes em `/mnt/games/animes` (35 min, ~85 MB/s); downloads 1 arquivo / 514.894.470 bytes em `/mnt/games/downloads` |
| `--verify` | rsync `-an` sem drift; 197 arquivos e os mesmos bytes dos dois lados |
| `--apply` | `.env` + `docker-compose.yml` de prod parameterizados (backup `.bak-20261031-182630`); `compose config` resolve `/animes` e `/downloads` para `/mnt/games` |
| containers | plex, sonarr, transmission, nginx `Up`; `warp` healthy |
| Plex | seção 3 `Animes` = 11 séries / 161 episódios; `Range: bytes=0-1023` em `/library/parts/1213` devolve **206** lendo `/animes/Azumanga/...` do volume novo |
| Sonarr | 29 séries, 105 arquivos de episódio; `diskspace` de `/animes` = 170,1 GiB livres de 620,9 |
| Transmission | `/downloads/tv-sonarr` mostra o torrent migrado |

Séries que o Sonarr lista sem pasta no disco (19 de 29) já estavam assim antes da cópia —
os dois lados têm exatamente os mesmos 12 diretórios e 197 arquivos (`diff` vazio).

## Rollback

A HDD fica intacta (montada read-only pelo mapper `hddfix`), então voltar é só config:

```bash
cd /opt/stacks/plex
cp .env.bak-<ts> .env
cp docker-compose.yml.bak-<ts> docker-compose.yml
docker compose up -d
```

## Notas

- NTFS nao tem hardlink: `copyusinghardlinks=False` já está no Sonarr (verificado no
  banco). Não ligar.
- Não apagar nada da HDD até o Plex tocar um ep do destino novo.
- `/mnt/hdd_storage` hoje é **pasta vazia no root** (HDD caiu em `/mnt/hdd_ro`): o
  preflight detecta e troca a origem sozinho, para nao "copiar" 0 byte e dizer ok.

## e2e (stack de inspecao) tambem mudou de disco

O e2e vivo (`/mnt/games/e2e-jellyfin`, projeto compose `e2e`, containers `e2e-*`) foi
refeito em 31/10/2026 com a midia no NVMe: `MEDIA_DIR=/mnt/games/e2e-jellyfin/animes` e
`DOWNLOAD_DIR=/mnt/games/e2e-jellyfin/downloads` — diretorios proprios do sandbox, **nao** a
biblioteca de producao (o Sonarr do e2e importa e renomeia arquivo: apontar para
`/mnt/games/animes` seria escrita dentro do acervo real).

- Sobras do HDD (config do Sonarr + banco do hub) arquivadas em
  `/mnt/games/e2e-jellyfin.bak-20261031`.
- `/mnt/hdd_storage` foi esvaziado: era pasta fantasma no root (o disco esta em `/mnt/hdd_ro`).
- Portas/nomes iguais aos de antes: nginx 8080/32561, jellyfin 8096, `NAME_PREFIX=e2e-`.

## 03/11/2026 — volta para o HDD (agora ext4), saindo do NVMe

Movimento inverso do runbook acima: o NVMe voltou a ser espaco de trabalho e a biblioteca +
o e2e foram para um HDD de 500 GB (`/dev/sdb1`, ext4, SMART PASSED com extended self-test
limpo, 53 h de uso). Números medidos:

| item | valor |
|---|---|
| biblioteca `/mnt/games/animes` -> `/mnt/hdd/animes` | 197 arquivos / 182.667.903.616 bytes (171 GiB) |
| downloads `/mnt/games/downloads` -> `/mnt/hdd/downloads` | 1 arquivo / 514.894.470 bytes |
| duracao do `--copy` | ~40 min, 111–120 MiB/s sustentados |
| `--verify` | contagem e bytes iguais nos dois trees; md5 de 10 arquivos grandes amostrados = 10/10 |
| e2e (`/mnt/games/e2e-jellyfin` -> `/mnt/hdd/e2e-jellyfin`) | 414 arquivos / 33.791.189 bytes |
| espaco liberado no NVMe | `/mnt/games` 452 -> 282 GiB usados |

Pontos que mudaram de estado e valem para o proximo run:

- `/mnt/hdd` entra no fstab por UUID (`defaults,noatime,nofail 0 2`). O disco vinha montado
  pelo udisks em `/run/media/ravi/HDD`, caminho que muda a cada boot e derruba o stack.
  A entrada morta de `/mnt/hdd_storage` (UUID de um disco que nao existe mais) saiu do fstab.
- `scripts/migrate-media.sh` agora: origem default = `/mnt/hdd/animes`, destino **obrigatorio**
  por env (`DST_MEDIA`/`DST_DOWNLOADS`), normaliza permissoes quando a origem e ntfs
  (775 dirs / 664 files) e falha se o compose nao usar `${MEDIA_DIR}`/`${DOWNLOAD_DIR}`
  (antes ele reescrevia caminho fixo do HDD velho).
- Hardlink no import continua impossivel, mas por outro motivo: `/animes` e `/downloads` sao
  dois binds distintos e o kernel recusa `link()` entre mount points (provado com alpine
  descartavel; um bind unico funciona). `copyUsingHardlinks=False` segue correto.
- O e2e roda de `/mnt/hdd/e2e-jellyfin` (SQLite agora em ext4, sem os locks do ntfs3) e usa
  `HUB_IMAGE=ghcr.io/ravileal/event-hub:1.4.0`, porque a imagem local `event-hub:local`
  tinha sido podada do host.
- Ordem de execucao: `docker compose down` no prod antes da copia (o transmission escreve em
  `/downloads`), `--apply` com `RESTART=0` e `up -d` depois; e2e derrubado, copiado, `.env`
  repontado e subido do diretorio novo.

