# TASK: migrar o jellyfin-refresh para comando + limpar os scripts mortos do Sonarr

## Contexto

`jellyfin-refresh.sh` é hoje um CustomScript **direto** no Sonarr (4 eventos) e é o último script que
faz ação fora do hub. Ele **não** é uma chamada simples: em Download/Upgrade faz `POST /Library/Refresh`
no Jellyfin; em SeriesDelete busca o item por **TVDB id** e deleta + **reinicia o Sonarr** (workaround
do bug #8770, cache de tracked downloads); em EpisodeFileDelete busca por **Path** e deleta. Logo vira
**comando** (não webhook).

## A) Executor: portar o script

Em `/home/ravi/projects/media-stack/executor/scripts/jellyfin-refresh.sh` (ler a fonte em
`scripts/jellyfin-refresh.sh` e **preservar a lógica**):

- Evento em `WEBHOOK_BUS_EVENTO`; campos usados: `evento`, `titulo`, `tvdb_id`, `caminho`.
- Tudo por env, **nunca hardcode**: `JELLYFIN_URL` (default `http://jellyfin:8096`),
  `JELLYFIN_API_KEY`, `SONARR_URL`, `SONARR_API_KEY`. A API key do Jellyfin **não pode ficar no
  script** (hoje ela está fixa no arquivo — o setup substitui; no comando ela vem do ambiente).
- Saída em **stdout** (o hub captura em `tentativas.saida`).
- Exit **0** em sucesso **e também quando não há nada a fazer** (item não encontrado = no-op, não é
  falha); exit **≠ 0** só em erro real (HTTP não-2xx, env faltando).
- Sem background, sem ler `/config/config.xml` (a chave do Sonarr vem do env).

## B) Stack

- `scripts/sonarr-bus-notify.sh`: o payload de **SeriesDelete** precisa incluir `tvdb_id`
  (`sonarr_series_tvdbid`) — é o que o jellyfin-refresh usa pra achar o item. SeriesAdd já manda.
- `scripts/bus-provisionar.py`: ativar `jellyfin-refresh` (tipo `comando`, 120000 ms) nos **três**
  tópicos: `midia.importada`, `serie.removida` e `arquivo.removido` (o mesmo comando assina os três;
  ele decide pelo campo `evento` — é o fan-out do hub fazendo o trabalho que era do script).
- `scripts/sonarr-customize.py`: com `BUS=1`, remover a notification `Jellyfin Refresh` **e limpar os
  scripts mortos** que não são mais usados dentro do container: `sonarr-licenca-br.sh`,
  `sonarr-prioriza-eps.sh`, `sonarr-import-progressivo.sh`, `ptbr-subs-notify.sh` e o log
  `bus-notify.log` (nome antigo). Idempotente, logando o que removeu. Com `BUS=0`, comportamento de hoje.
- `scripts/jellyfin-setup.py`: com `BUS=1`, **não** instalar o `jellyfin-refresh.sh` no container nem
  criar a notification (vira comando); o resto do setup do Jellyfin continua igual.
- `docker-compose.bus.yml`: acrescentar `JELLYFIN_URL` e `JELLYFIN_API_KEY` à lista de
  `--executor-env` (a chave vem do ambiente do host/`.env`, **nunca do repo**).

## Verificação

- `bash -n` nos shell, `python3 -m py_compile` nos .py, e um teste local do script portado com um
  `WEBHOOK_BUS_EVENTO` falso apontando para um mock (não precisa de Docker).
- NÃO mexer em nada fora de `/home/ravi/projects/media-stack`.
