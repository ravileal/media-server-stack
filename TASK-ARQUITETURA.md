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
| Grab               | episode.prioridade   | fonte, event, titulo, episodes, download_id |
| Download           | media.importada       | fonte, event, titulo, path, season     |
| Upgrade            | media.importada       | idem                                          |
| SeriesAdd          | media.adicionada      | fonte, event, titulo, series_id, tvdb_id     |
| SeriesDelete       | series.removida        | fonte, event, titulo, series_id              |
| EpisodeFileDelete  | file.removido      | fonte, event, titulo, path, season     |
| Rename             | file.renomeado     | fonte, event, titulo, path, season     |
| Test               | (não publica)         | responde `ok (bus em <url>)`                  |

- Variáveis do Sonarr sempre com fallback empty (`${sonarr_x:-}`).
- Log em `/config/scripts/sonarr-bus-notify.log` (o script mudou de name).
- `BUS_URL` (default `http://bus:8095`).
- Event unknown: loga e sai 0, sem publicar.

## 2. `scripts/sonarr-customize.py` — uma notification com TODOS os events

- Create/atualizar a notification `Bus: all events` (CustomScript) com onGrab, onDownload,
  onImport, onUpgrade, onRename, onSeriesAdd, onSeriesDelete e onEpisodeFileDelete = true,
  apontando para `/config/scripts/sonarr-bus-notify.sh`.
- **Desligar o path direto**: remover a notification `PT-BR Subs → Tradução`
  (`translator-notify.sh`) — quem delivery isso agora é o hub (o `translator` é subscriber de
  `media.importada`). Idempotente: se existir, deleta e avisa no log.
- Keep `license-br`, `prioritize-episodes` e `progressive-import` por enquanto (viram command depois).

## 3. `scripts/bus-provisionar.py` (NOVO) — a topologia do hub num lugar só

Idempotente. Creates os tópicos e os subscribers ativos; os ainda não ligados ficam comentados na
table (documentados, não criados):

| tópico               | subscriber         | tipo    | destino                                         |
|----------------------|-------------------|---------|-------------------------------------------------|
| media.importada      | translator         | webhook | `http://translator:8080/events` (4 tent./5s)    |
| episode.prioridade  | prioritize-episodes      | command | `prioritize-episodes` (comentado até portar o script)  |
| media.adicionada     | license-br        | command | `license-br` (comentado)                        |
| series.removida       | seerr-sync        | webhook | (comentado — a fazer)                           |
| file.removido     | limpar-residuo    | command | (comentado — a fazer)                           |
| subtitle.status       | jellyfin-refresh  | webhook | (comentado — a fazer)                           |

- `BUS_URL` por env (default `http://bus:8095`), como nos outros scripts.
- Imprime o que criou/pulou, sem quebrar se já existir.

## 4. `translator/app.py` — publicar `subtitle.status`

- Depois de cada tradução (success **ou** failure), publicar em `subtitle.status`:
  `{fonte:"translator", event:"translation", status:"ok"|"failure", file, motivo, segundos}`.
- Fire-and-forget: nunca pode fazer a tradução falhar por causa disso (try/except + log).
- `BUS_URL` por env (default `http://bus:8095`).
- **Sem servidor new** — é um POST de saída, nada de listener.

## Verificação

- `bash -n` nos scripts shell e `python3 -m py_compile` nos .py.
- NÃO mexer em nada fora de `/home/ravi/projects/media-stack`.
