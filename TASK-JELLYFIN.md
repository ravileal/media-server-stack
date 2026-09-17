# TASK: migrar o jellyfin-refresh para command + limpar os scripts mortos do Sonarr

## Contexto

`jellyfin-refresh.sh` é hoje um CustomScript **direto** no Sonarr (4 events) e é o último script que
faz ação fora do hub. Ele **não** é uma chamada simples: em Download/Upgrade faz `POST /Library/Refresh`
no Jellyfin; em SeriesDelete busca o item por **TVDB id** e deleta + **restarts o Sonarr** (workaround
do bug #8770, cache de tracked downloads); em EpisodeFileDelete busca por **Path** e deleta. Logo vira
**command** (não webhook).

## A) Executor: portar o script

Em `/home/ravi/projects/media-stack/executor/scripts/jellyfin-refresh.sh` (ler a fonte em
`scripts/jellyfin-refresh.sh` e **preservar a lógica**):

- Event em `WEBHOOK_BUS_EVENT`; fields usados: `event`, `titulo`, `tvdb_id`, `path`.
- Tudo por env, **nunca hardcode**: `JELLYFIN_URL` (default `http://jellyfin:8096`),
  `JELLYFIN_API_KEY`, `SONARR_URL`, `SONARR_API_KEY`. A API key do Jellyfin **não pode ficar no
  script** (hoje ela está fixa no file — o setup substitui; no command ela vem do ambiente).
- Saída em **stdout** (o hub captura em `tentativas.output`).
- Exit **0** em success **e também quando não há nada a fazer** (item não found = no-op, não é
  failure); exit **≠ 0** só em error real (HTTP não-2xx, env faltando).
- Sem background, sem ler `/config/config.xml` (a key do Sonarr vem do env).

## B) Stack

- `scripts/sonarr-bus-notify.sh`: o payload de **SeriesDelete** precisa incluir `tvdb_id`
  (`sonarr_series_tvdbid`) — é o que o jellyfin-refresh usa pra achar o item. SeriesAdd já manda.
- `scripts/bus-provisionar.py`: ativar `jellyfin-refresh` (tipo `command`, 120000 ms) nos **três**
  tópicos: `media.importada`, `series.removida` e `file.removido` (o mesmo command assina os três;
  ele decide pelo campo `event` — é o fan-out do hub fazendo o trabalho que era do script).
- `scripts/sonarr-customize.py`: com `BUS=1`, remover a notification `Jellyfin Refresh` **e limpar os
  scripts mortos** que não são mais usados dentro do container: `sonarr-license-br.sh`,
  `sonarr-prioritize-episodes.sh`, `sonarr-progressive-import.sh`, `translator-notify.sh` e o log
  `bus-notify.log` (name antigo). Idempotente, logando o que removeu. Com `BUS=0`, comportamento de hoje.
- `scripts/jellyfin-setup.py`: com `BUS=1`, **não** install o `jellyfin-refresh.sh` no container nem
  create a notification (vira command); o resto do setup do Jellyfin continua igual.
- `docker-compose.bus.yml`: acrescentar `JELLYFIN_URL` e `JELLYFIN_API_KEY` à lista de
  `--executor-env` (a key vem do ambiente do host/`.env`, **nunca do repo**).

## Verificação

- `bash -n` nos shell, `python3 -m py_compile` nos .py, e um test local do script portado com um
  `WEBHOOK_BUS_EVENT` falso apontando para um mock (não precisa de Docker).
- NÃO mexer em nada fora de `/home/ravi/projects/media-stack`.
