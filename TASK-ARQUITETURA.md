# TASK: arquitetura proposta — todos os producers no hub, caminhos diretos desligados

## 0. Ordem importa

Os tópicos têm que existir **antes** de qualquer producer publicar (tópico missing → HTTP 404 e
o event se perde, porque o producer é fire-and-forget). Então: primeiro a topologia (seção 3),
depois o resto.

## 1. `scripts/sonarr-bus-notify.sh` — todos os events, um tópico por event

Keep o formato atual (fire-and-forget com subshell, log, `Test` responde ok), mas mapeando
`sonarr_eventtype` → tópico:

| event Sonarr      | tópico                | fields do payload                             |
|--------------------|-----------------------|-----------------------------------------------|
| Grab               | episode.grabbed   | source, event, title, episodes, download_id |
| Download           | media.imported       | source, event, title, path, season     |
| Upgrade            | media.imported       | idem                                          |
| SeriesAdd          | media.added      | source, event, title, series_id, tvdb_id     |
| SeriesDelete       | series.removed        | source, event, title, series_id              |
| EpisodeFileDelete  | file.removed      | source, event, title, path, season     |
| Rename             | file.renamed     | source, event, title, path, season     |
| Test               | (não publica)         | responde `ok (hub em <url>)`                  |

- Variáveis do Sonarr sempre com fallback empty (`${sonarr_x:-}`).
- Log em `/config/scripts/sonarr-bus-notify.log` (o script mudou de name).
- `HUB_URL` (default `http://hub:8095`).
- Event unknown: loga e sai 0, sem publicar.

## 2. `scripts/sonarr-customize.py` — uma notification com TODOS os events

- Create/atualizar a notification `Hub: all events` (CustomScript) com onGrab, onDownload,
  onImport, onUpgrade, onRename, onSeriesAdd, onSeriesDelete e onEpisodeFileDelete = true,
  apontando para `/config/scripts/sonarr-bus-notify.sh`.
- **Desligar o path direto**: remover a notification `PT-BR Subs → Tradução`
  (`translator-notify.sh`) — quem delivery isso agora é o hub (o `translator` é subscriber de
  `media.imported`). Idempotente: se existir, deleta e avisa no log.
- Keep `license-br`, `prioritize-episodes` e `progressive-import` por enquanto (viram command depois).

## 3. `scripts/bus-provisionar.py` (NOVO) — a topologia do hub num lugar só

Idempotente. Creates os tópicos e os subscribers ativos; os ainda não ligados ficam comentados na
table (documentados, não criados):

| tópico               | subscriber         | tipo    | destino                                         |
|----------------------|-------------------|---------|-------------------------------------------------|
| media.imported      | translator         | webhook | `http://translator:8080/events` (4 tent./5s)    |
| episode.grabbed  | prioritize-episodes      | command | `prioritize-episodes` (comentado até portar o script)  |
| media.added     | license-br        | command | `license-br` (comentado)                        |
| series.removed       | seerr-sync        | webhook | (comentado — a fazer)                           |
| file.removed     | limpar-residuo    | command | (comentado — a fazer)                           |
| subtitle.status       | jellyfin-refresh  | webhook | (comentado — a fazer)                           |

- `HUB_URL` por env (default `http://hub:8095`), como nos outros scripts.
- Imprime o que criou/pulou, sem quebrar se já existir.

## 4. `translator/app.py` — publicar `subtitle.status`

- Depois de cada tradução (success **ou** failure), publicar em `subtitle.status`:
  `{source:"translator", event:"translation", status:"ok"|"failure", file, reason, seconds}`.
- Fire-and-forget: nunca pode fazer a tradução falhar por causa disso (try/except + log).
- `HUB_URL` por env (default `http://hub:8095`).
- **Sem servidor new** — é um POST de saída, nada de listener.

## Verificação

- `bash -n` nos scripts shell e `python3 -m py_compile` nos .py.
- NÃO mexer em nada fora de `/home/ravi/projects/media-stack`.
