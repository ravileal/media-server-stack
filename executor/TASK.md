# TASK: imagem `bus-executor` — os scripts que o hub executa

O webhook-bus cria um **container descartável** desta imagem por execução. O container:

- recebe o evento pelas variáveis `WEBHOOK_BUS_EVENTO` (JSON), `WEBHOOK_BUS_EVENTO_ID`,
  `WEBHOOK_BUS_TENTATIVA`
- recebe o **nome do comando** como primeiro argumento (`argv[1]`)
- resolve o nome para um script em `/scripts/<nome>.{py,sh}` — **só o que existe ali roda**; a
  allowlist é o próprio diretório
- deixa stdout/stderr passarem direto (o hub lê os logs)
- **exit code 0 = sucesso**; diferente de 0 = falha (o hub retenta pelo backoff do assinante)

## Entregar

- `executor/Dockerfile` — `FROM python:3.12-slim`, copia os scripts, `ENTRYPOINT ["python3","/runner.py"]`
- `executor/runner.py` — resolve `argv[1]` em `/scripts`, escolhe o interpretador pela extensão
  (`.py` → python3, `.sh` → sh), executa **herdando stdout/stderr**, propaga o exit code.
  Nome inexistente → imprime `comando desconhecido: <nome>`, lista os disponíveis e sai com **64**.
- `executor/scripts/eco.py` — comando de exemplo e de teste: imprime o id do evento, a tentativa e o
  JSON recebido, e sai 0. É o que o E2E vai usar.
- `executor/README.md` — como adicionar um script e que o `comando` do assinante é o **nome do
  arquivo** (sem extensão).

Sem rede obrigatória, sem estado, sem mounts. O container morre depois de cada execução.
