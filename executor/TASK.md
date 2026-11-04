# TASK: image `hub-executor` — os scripts que o hub runs

O event-hub creates um **container descartável** desta image por execução. O container:

- receives o event pelas variáveis `EVENT_HUB_EVENT` (JSON), `EVENT_HUB_EVENT_ID`,
  `EVENT_HUB_ATTEMPT`
- receives o **name do command** como primeiro argumento (`argv[1]`)
- resolve o name para um script em `/scripts/<name>.{py,sh}` — **só o que existe ali roda**; a
  allowlist é o próprio diretório
- deixa stdout/stderr passarem direto (o hub lê os logs)
- **exit code 0 = success**; diferente de 0 = failure (o hub retenta pelo backoff do subscriber)

## Entregar

- `executor/Dockerfile` — `FROM python:3.12-slim`, copia os scripts, `ENTRYPOINT ["python3","/runner.py"]`
- `executor/runner.py` — resolve `argv[1]` em `/scripts`, escolhe o interpretador pela extensão
  (`.py` → python3, `.sh` → sh), runs **herdando stdout/stderr**, propaga o exit code.
  Name missing → imprime `command unknown: <name>`, lista os disponíveis e sai com **64**.
- `executor/scripts/echo.py` — command de example e de test: imprime o id do event, a tentativa e o
  JSON received, e sai 0. É o que o E2E vai usar.
- `executor/README.md` — como adicionar um script e que o `command` do subscriber é o **name do
  file** (sem extensão).

Sem network obrigatória, sem estado, sem mounts. O container morre depois de cada execução.

`scripts/lib/` guarda helpers compartilhados (ex.: `episode-files.sh`, sourced pelos commands).
Não é um command: o runner só resolve arquivos diretamente em `/scripts`, então `lib/` nunca é
executado pelo nome.
