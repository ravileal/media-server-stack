# bus-executor

Imagem descartavel que o [webhook-bus] usa para executar **um** script por evento.
O container nasce, roda e morre — sem estado e sem mounts. A rede e definida pelo
hub (`--executor-rede`); a imagem traz `bash`, `curl` e `jq` para os comandos
falarem com as APIs do stack.

## Como o hub chama

- `argv[1]` (entrada do `ENTRYPOINT`) = **nome do comando**, que e o **nome do arquivo**
  em `/scripts` **sem a extensao**. O runner resolve `.py` (python3) ou `.sh` (bash).
- O evento chega por variavel de ambiente:
  - `WEBHOOK_BUS_EVENTO` — evento em JSON
  - `WEBHOOK_BUS_EVENTO_ID` — id do evento
  - `WEBHOOK_BUS_TENTATIVA` — numero da tentativa
- `stdout`/`stderr` passam direto (o hub guarda em `tentativas.saida`).
- **exit code 0 = sucesso**; diferente de 0 = falha e o hub retenta pelo backoff do
  assinante. Nome inexistente imprime `comando desconhecido: <nome>` e sai com **64**.

## Variaveis de ambiente esperadas

Contexto do hub (sempre):

| variavel | descricao |
|----------|-----------|
| `WEBHOOK_BUS_EVENTO` | evento em JSON |
| `WEBHOOK_BUS_EVENTO_ID` | id do evento |
| `WEBHOOK_BUS_TENTATIVA` | numero da tentativa |

Campos do evento (JSON) que os comandos usam: `evento`, `titulo`, `series_id`,
`episodios`, `download_id`, `caminho`, `temporada`, `tvdb_id` (depende do topico).

APIs do stack (por env, **nunca fixas no codigo**; vem do hub/`.env`):

| variavel | obrigatoria | descricao |
|----------|-------------|-----------|
| `SONARR_URL` | sim | ex.: `http://sonarr:8989` |
| `SONARR_API_KEY` | sim | chave da API do Sonarr (nao entra no repo) |
| `JELLYFIN_URL` | sim* | ex.: `http://jellyfin:8096` (default `http://jellyfin:8096`) |
| `JELLYFIN_API_KEY` | sim* | chave da API do Jellyfin (nao entra no repo) |
| `TRANSMISSION_URL` | sim* | ex.: `http://transmission:9091/transmission/rpc` |
| `TRANSMISSION_USER` | nao | vazio = sem auth |
| `TRANSMISSION_PASS` | nao | vazio = sem auth |
| `JUSTWATCH_URL` | nao | default `https://apis.justwatch.com/graphql` |

\* usada pelos comandos que falam com o Transmission.

Variaveis opcionais de cada comando:

| comando | variaveis (default) |
|---------|---------------------|
| `prioriza-eps` | `PRIORIZA_EPS_PRIMEIROS` (3), `PRIORIZA_EPS_BAIXOS` (0), `PRIORIZA_EPS_SEQUENCIAL` (1), `PRIORIZA_EPS_POR_ARQUIVO` (1), `PRIORIZA_EPS_PRIMEIROS_PACK` (2), `PRIORIZA_EPS_TENTATIVAS` (20) |
| `licenca-br` | `LICENCA_BR_ESPERA` (90) — segundos antes do `MissingEpisodeSearch`; `0` pula a espera |
| `import-progressivo` | `IMPORT_PROGRESSIVO_INTERVALO` (60), `IMPORT_PROGRESSIVO_MAX_CICLOS` (720), `IMPORT_PROGRESSIVO_TIMEOUT` (280) |

Os comandos sao **sincronos** (sem background): quem espera e o `timeout_ms` do
assinante. Os tetos de tempo (`LICENCA_BR_ESPERA`, `IMPORT_PROGRESSIVO_TIMEOUT`)
existem pra sair 0 antes do timeout do hub. Sao **idempotentes**: se a acao ja
foi feita, sai 0 com uma linha explicando.

## Comandos

| comando | topico | o que faz |
|---------|--------|-----------|
| `prioriza-eps` | `episodio.prioridade` | reordena a fila do Transmission da serie por temporada/episodio |
| `licenca-br` | `midia.adicionada` | detecta a licenca BR no JustWatch e aplica o Quality Profile |
| `import-progressivo` | `midia.importada` | importa os arquivos de um pack conforme terminam de baixar |
| `jellyfin-refresh` | `midia.importada`, `serie.removida`, `arquivo.removido` | sincroniza o Jellyfin: refresh no import; apaga o item (serie por tvdb_id, ep por caminho) e reinicia o Sonarr no SeriesDelete |

## Adicionar um script

1. Crie `executor/scripts/<nome>.py` (roda com `python3`) ou `executor/scripts/<nome>.sh`
   (roda com `bash`). A allowlist e o proprio diretorio: **so o que existe ali roda**.
2. Leia o evento de `WEBHOOK_BUS_EVENTO` e as APIs das variaveis de ambiente;
   escreva tudo em stdout/stderr e termine com 0 (sucesso) ou != 0 (falha).
3. No assinante do bus, use `comando: <nome>` — o nome do arquivo **sem extensao**.
4. Reconstrua a imagem (`docker build -t bus-executor:local executor/`).

### Exemplo minimo

```python
# executor/scripts/eco.py  ->  comando: eco
import os
print(os.environ.get("WEBHOOK_BUS_EVENTO_ID"), os.environ.get("WEBHOOK_BUS_EVENTO"))
```

## Testar localmente

Sem Docker, simulando as variaveis e passando o nome do comando:

```sh
WEBHOOK_BUS_SCRIPTS_DIR=executor/scripts \
WEBHOOK_BUS_EVENTO='{"fonte":"teste"}' WEBHOOK_BUS_EVENTO_ID=42 WEBHOOK_BUS_TENTATIVA=1 \
  python3 executor/runner.py eco
```

Os comandos que falam com as APIs podem ser testados apontando `SONARR_URL`,
`TRANSMISSION_URL` e `JUSTWATCH_URL` para um mock local, com um
`WEBHOOK_BUS_EVENTO` falso:

```sh
WEBHOOK_BUS_SCRIPTS_DIR=executor/scripts \
SONARR_URL=http://127.0.0.1:8899 SONARR_API_KEY=teste \
TRANSMISSION_URL=http://127.0.0.1:8899/transmission/rpc \
JUSTWATCH_URL=http://127.0.0.1:8899/graphql \
LICENCA_BR_ESPERA=0 \
WEBHOOK_BUS_EVENTO='{"titulo":"Anime X","series_id":1}' \
  python3 executor/runner.py licenca-br
```

Em produção `WEBHOOK_BUS_SCRIPTS_DIR` não é definida e o `runner.py` usa `/scripts`.

[webhook-bus]: ../README.md
