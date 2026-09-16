# bus-executor

Imagem descartavel que o [webhook-bus] usa para executar **um** script por evento.
O container nao tem rede obrigatoria, estado nem mounts — nasce, roda e morre.

## Como o hub chama

- `argv[1]` (entrada do `ENTRYPOINT`) = **nome do comando**, que e o **nome do arquivo**
  em `/scripts` **sem a extensao**.
- O evento chega por variavel de ambiente:
  - `WEBHOOK_BUS_EVENTO` — evento em JSON
  - `WEBHOOK_BUS_EVENTO_ID` — id do evento
  - `WEBHOOK_BUS_TENTATIVA` — numero da tentativa
- `stdout`/`stderr` passam direto (o hub le os logs).
- **exit code 0 = sucesso**; diferente de 0 = falha e o hub retenta pelo backoff do
  assinante. Nome inexistente imprime `comando desconhecido: <nome>` e sai com **64**.

## Adicionar um script

1. Crie `executor/scripts/<nome>.py` (roda com `python3`) ou `executor/scripts/<nome>.sh`
   (roda com `sh`). A allowlist e o proprio diretorio: **so o que existe ali roda**.
2. No assinante do bus, use `comando: <nome>` — o nome do arquivo **sem extensao**.
3. Reconstrua a imagem (`docker build -t bus-executor:local executor/`).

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

Em produção `WEBHOOK_BUS_SCRIPTS_DIR` não é definida e o `runner.py` usa `/scripts`.

[webhook-bus]: ../README.md
