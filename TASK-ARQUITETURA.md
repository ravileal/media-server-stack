# TASK: arquitetura proposta — todos os produtores no hub, caminhos diretos desligados

## 0. Ordem importa

Os tópicos têm que existir **antes** de qualquer produtor publicar (tópico inexistente → HTTP 404 e
o evento se perde, porque o produtor é fire-and-forget). Então: primeiro a topologia (seção 3),
depois o resto.

## 1. `scripts/sonarr-bus-notify.sh` — todos os eventos, um tópico por evento

Manter o formato atual (fire-and-forget com subshell, log, `Test` responde ok), mas mapeando
`sonarr_eventtype` → tópico:

| evento Sonarr      | tópico                | campos do payload                             |
|--------------------|-----------------------|-----------------------------------------------|
| Grab               | episodio.prioridade   | fonte, evento, titulo, episodios, download_id |
| Download           | midia.importada       | fonte, evento, titulo, caminho, temporada     |
| Upgrade            | midia.importada       | idem                                          |
| SeriesAdd          | midia.adicionada      | fonte, evento, titulo, series_id, tvdb_id     |
| SeriesDelete       | serie.removida        | fonte, evento, titulo, series_id              |
| EpisodeFileDelete  | arquivo.removido      | fonte, evento, titulo, caminho, temporada     |
| Rename             | arquivo.renomeado     | fonte, evento, titulo, caminho, temporada     |
| Test               | (não publica)         | responde `ok (bus em <url>)`                  |

- Variáveis do Sonarr sempre com fallback vazio (`${sonarr_x:-}`).
- Log em `/config/scripts/sonarr-bus-notify.log` (o script mudou de nome).
- `BUS_URL` (default `http://bus:8095`).
- Evento desconhecido: loga e sai 0, sem publicar.

## 2. `scripts/sonarr-customize.py` — uma notification com TODOS os eventos

- Criar/atualizar a notification `Bus: todos os eventos` (CustomScript) com onGrab, onDownload,
  onImport, onUpgrade, onRename, onSeriesAdd, onSeriesDelete e onEpisodeFileDelete = true,
  apontando para `/config/scripts/sonarr-bus-notify.sh`.
- **Desligar o caminho direto**: remover a notification `PT-BR Subs → Tradução`
  (`ptbr-subs-notify.sh`) — quem entrega isso agora é o hub (o `ptbr-subs` é assinante de
  `midia.importada`). Idempotente: se existir, deleta e avisa no log.
- Manter `licenca-br`, `prioriza-eps` e `import-progressivo` por enquanto (viram comando depois).

## 3. `scripts/bus-provisionar.py` (NOVO) — a topologia do hub num lugar só

Idempotente. Cria os tópicos e os assinantes ativos; os ainda não ligados ficam comentados na
tabela (documentados, não criados):

| tópico               | assinante         | tipo    | destino                                         |
|----------------------|-------------------|---------|-------------------------------------------------|
| midia.importada      | ptbr-subs         | webhook | `http://ptbr-subs:8080/eventos` (4 tent./5s)    |
| episodio.prioridade  | prioriza-eps      | comando | `prioriza-eps` (comentado até portar o script)  |
| midia.adicionada     | licenca-br        | comando | `licenca-br` (comentado)                        |
| serie.removida       | seerr-sync        | webhook | (comentado — a fazer)                           |
| arquivo.removido     | limpar-residuo    | comando | (comentado — a fazer)                           |
| legenda.status       | jellyfin-refresh  | webhook | (comentado — a fazer)                           |

- `BUS_URL` por env (default `http://bus:8095`), como nos outros scripts.
- Imprime o que criou/pulou, sem quebrar se já existir.

## 4. `ptbr-subs/app.py` — publicar `legenda.status`

- Depois de cada tradução (sucesso **ou** falha), publicar em `legenda.status`:
  `{fonte:"ptbr-subs", evento:"traducao", status:"ok"|"falha", arquivo, motivo, segundos}`.
- Fire-and-forget: nunca pode fazer a tradução falhar por causa disso (try/except + log).
- `BUS_URL` por env (default `http://bus:8095`).
- **Sem servidor novo** — é um POST de saída, nada de listener.

## Verificação

- `bash -n` nos scripts shell e `python3 -m py_compile` nos .py.
- NÃO mexer em nada fora de `/home/ravi/projects/media-stack`.
