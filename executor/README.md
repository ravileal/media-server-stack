# bus-executor

Image disposable que o [webhook-bus] usa para run **um** script por event.
O container nasce, roda e morre — sem estado e sem mounts. A network e definida pelo
hub (`--executor-network`); a image traz `bash`, `curl` e `jq` para os commands
falarem com as APIs do stack.

## Como o hub chama

- `argv[1]` (input do `ENTRYPOINT`) = **name do command**, que e o **name do file**
  em `/scripts` **sem a extensao**. O runner resolve `.py` (python3) ou `.sh` (bash).
- O event chega por variavel de ambiente:
  - `WEBHOOK_BUS_EVENT` — event em JSON
  - `WEBHOOK_BUS_EVENT_ID` — id do event
  - `WEBHOOK_BUS_ATTEMPT` — numero da tentativa
- `stdout`/`stderr` passam direto (o hub guarda em `tentativas.output`).
- **exit code 0 = success**; diferente de 0 = failure e o hub retenta pelo backoff do
  subscriber. Name missing imprime `command unknown: <name>` e sai com **64**.

## Variaveis de ambiente esperadas

Contexto do hub (sempre):

| variavel | descricao |
|----------|-----------|
| `WEBHOOK_BUS_EVENT` | event em JSON |
| `WEBHOOK_BUS_EVENT_ID` | id do event |
| `WEBHOOK_BUS_ATTEMPT` | numero da tentativa |

Fields do event (JSON) que os commands usam: `event`, `titulo`, `series_id`,
`episodes`, `download_id`, `path`, `season`, `tvdb_id` (depende do topic).

APIs do stack (por env, **nunca fixas no codigo**; vem do hub/`.env`):

| variavel | obrigatoria | descricao |
|----------|-------------|-----------|
| `SONARR_URL` | sim | ex.: `http://sonarr:8989` |
| `SONARR_API_KEY` | sim | key da API do Sonarr (nao entra no repo) |
| `JELLYFIN_URL` | sim* | ex.: `http://jellyfin:8096` (default `http://jellyfin:8096`) |
| `JELLYFIN_API_KEY` | sim* | key da API do Jellyfin (nao entra no repo) |
| `TRANSMISSION_URL` | sim* | ex.: `http://transmission:9091/transmission/rpc` |
| `TRANSMISSION_USER` | nao | empty = sem auth |
| `TRANSMISSION_PASS` | nao | empty = sem auth |
| `JUSTWATCH_URL` | nao | default `https://apis.justwatch.com/graphql` |

\* usada pelos commands que falam com o Transmission.

Variaveis opcionais de cada command:

| command | variaveis (default) |
|---------|---------------------|
| `prioritize-episodes` | `PRIORIZA_EPS_PRIMEIROS` (3), `PRIORIZA_EPS_BAIXOS` (0), `PRIORIZA_EPS_SEQUENCIAL` (1), `PRIORIZA_EPS_POR_ARQUIVO` (1), `PRIORIZA_EPS_PRIMEIROS_PACK` (2), `PRIORIZA_EPS_TENTATIVAS` (20) |
| `license-br` | `LICENCA_BR_ESPERA` (90) — segundos antes do `MissingEpisodeSearch`; `0` pula a espera |
| `progressive-import` | `IMPORT_PROGRESSIVO_INTERVALO` (60), `IMPORT_PROGRESSIVO_MAX_CICLOS` (720), `IMPORT_PROGRESSIVO_TIMEOUT` (280) |

Os commands sao **sincronos** (sem background): quem espera e o `timeout_ms` do
subscriber. Os tetos de tempo (`LICENCA_BR_ESPERA`, `IMPORT_PROGRESSIVO_TIMEOUT`)
existem pra sair 0 antes do timeout do hub. Sao **idempotentes**: se a acao ja
foi feita, sai 0 com uma line explicando.

## Commands

| command | topic | o que faz |
|---------|--------|-----------|
| `prioritize-episodes` | `episode.prioridade` | reordena a queue do Transmission da series por season/episode |
| `license-br` | `media.adicionada` | detecta a license BR no JustWatch e applies o Quality Profile |
| `progressive-import` | `media.importada` | importa os files de um pack conforme terminam de baixar |
| `jellyfin-refresh` | `media.importada`, `series.removida`, `file.removido` | sincroniza o Jellyfin: refresh no import; apaga o item (series por tvdb_id, ep por path) e restarts o Sonarr no SeriesDelete |

## Adicionar um script

1. Crie `executor/scripts/<name>.py` (roda com `python3`) ou `executor/scripts/<name>.sh`
   (roda com `bash`). A allowlist e o proprio directory: **so o que existe ali roda**.
2. Leia o event de `WEBHOOK_BUS_EVENT` e as APIs das variaveis de ambiente;
   escreva tudo em stdout/stderr e termine com 0 (success) ou != 0 (failure).
3. No subscriber do bus, use `command: <name>` — o name do file **sem extensao**.
4. Reconstrua a image (`docker build -t bus-executor:local executor/`).

### Example minimo

```python
# executor/scripts/echo.py  ->  command: echo
import os
print(os.environ.get("WEBHOOK_BUS_EVENT_ID"), os.environ.get("WEBHOOK_BUS_EVENT"))
```

## Testar localmente

Sem Docker, simulando as variaveis e passando o name do command:

```sh
WEBHOOK_BUS_SCRIPTS_DIR=executor/scripts \
WEBHOOK_BUS_EVENT='{"fonte":"test"}' WEBHOOK_BUS_EVENT_ID=42 WEBHOOK_BUS_ATTEMPT=1 \
  python3 executor/runner.py echo
```

Os commands que falam com as APIs podem ser testados apontando `SONARR_URL`,
`TRANSMISSION_URL` e `JUSTWATCH_URL` para um mock local, com um
`WEBHOOK_BUS_EVENT` falso:

```sh
WEBHOOK_BUS_SCRIPTS_DIR=executor/scripts \
SONARR_URL=http://127.0.0.1:8899 SONARR_API_KEY=test \
TRANSMISSION_URL=http://127.0.0.1:8899/transmission/rpc \
JUSTWATCH_URL=http://127.0.0.1:8899/graphql \
LICENCA_BR_ESPERA=0 \
WEBHOOK_BUS_EVENT='{"titulo":"Anime X","series_id":1}' \
  python3 executor/runner.py license-br
```

Em produção `WEBHOOK_BUS_SCRIPTS_DIR` não é definida e o `runner.py` usa `/scripts`.

[webhook-bus]: ../README.md
