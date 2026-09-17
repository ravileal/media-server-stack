# TASK: migrar license-br, prioritize-episodes e progressive-import para execução por command

Os três scripts hoje são **hooks diretos** dentro do container do Sonarr. Aqui eles viram **commands
do hub**: o hub creates um container descartável do `bus-executor`, roda o script com o event no
ambiente, lê a saída e mata o container. Só depois disso a notification direta é removida (senão a
ação roda duas vezes).

Dois repos envolvidos: o hub em `/home/ravi/projects/webhook-bus` e a stack em
`/home/ravi/projects/media-stack`.

## A) Hub: passar ambiente do hub para o container do executor

No `/home/ravi/projects/webhook-bus`:

- Flag new `--executor-env <NOME>` (repetível). Cada `NOME` é **repassado do ambiente do próprio
  hub** para o container do executor (mesmo contrato do `docker run -e NOME`: repassa o value que o
  hub tem, não aceita `NOME=value`). Name sem value no ambiente do hub → o warning vai pro log e ele
  não é repassado (não pode derrubar a delivery).
- Essas variáveis entram na createsção do container, junto com as `WEBHOOK_BUS_*`.
- Test/verificação: `cargo test` e `cargo build --release` passando. Nada mais muda de contrato.

## B) Executor: image com as ferramentas + os 3 scripts portados

Em `/home/ravi/projects/media-stack/executor/`:

- `Dockerfile`: garantir `bash`, `curl` e `jq` na image (o runtime é `python:3.12-slim`).
- Portar os três scripts do Sonarr para `executor/scripts/` (names **sem extensão** ou com `.sh` —
  o runner já resolve `.py`/`.sh` pelo name). Ler a fonte em `scripts/` deste repo e **preservar a
  lógica**; mudar só o que for necessário para rodar como command:

  1. **Input**: o event chega em `WEBHOOK_BUS_EVENT` (JSON). Use os fields dele
     (`titulo`, `series_id`, `episodes`, `download_id`, `path`, `season`) em vez das
     variáveis `sonarr_*`.
  2. **APIs por env** (nunca fixas no código): `SONARR_URL` (ex.: `http://sonarr:8989`),
     `SONARR_API_KEY`, `TRANSMISSION_URL` (ex.: `http://transmission:9091/transmission/rpc`) e,
     opcionais, `TRANSMISSION_USER`/`TRANSMISSION_PASS` (vazios = sem auth).
  3. **Saída**: tudo em **stdout/stderr** (o hub captura e guarda em `tentativas.output`); o log em
     file sai. Terminar com **exit 0** em success e **≠ 0** em failure (o hub retenta).
  4. **Sem background**: o container morre quando o command retorna. O polling que hoje roda
     destacado tem que ser **síncrono**, e o `timeout_ms` do subscriber cobre a espera.
  5. Idempotente: se a ação já foi feita, sai 0 com uma line explicando (não é failure).

- `executor/README.md`: como adicionar um script e a lista das variáveis de ambiente esperadas.

## C) Stack: ligar os commands e desligar os diretos

Em `/home/ravi/projects/media-stack`:

- `scripts/bus-provisionar.py`: ativar (**descomentar**) os subscribers de command, com os names dos
  scripts e `timeout_ms` adequado:
  - `episode.prioridade` → `prioritize-episodes` (command, 120000 ms)
  - `media.adicionada` → `license-br` (command, 120000 ms)
  - `file.removido` → `limpar-residuo` (keep comentado — script não existe ainda)
  - `media.importada` → **adicionar** `progressive-import` (command, **300000 ms**) — ele divide o
    tópico com os outros
- `scripts/sonarr-customize.py`: com `BUS=1`, **remover** as três notifications diretas
  (`Licença BR → Profile`, `Prioritize Episodes (queue)`, `Import Progressive (pack)`) e **não**
  install os scripts correspondentes no container do Sonarr. Com `BUS=0`, comportamento de hoje
  (instala os diretos). Idempotente, e o log diz o que removeu.
- `scripts/sonarr-bus-notify.sh`: o payload do **Grab** precisa incluir `series_id` (hoje não
  inclui) — os dois commands de Grab usam esse campo. Keep os demais fields como estão.
- `docker-compose.bus.yml`: passar o ambiente para os commands e a network do executor:
  - `--executor-env SONARR_API_KEY` (e `TRANSMISSION_USER`/`TRANSMISSION_PASS` se existirem)
  - `--executor-network` apontando para a **network real** (env `BUS_EXECUTOR_NETWORK`, default
    `media_net`; no e2e é `e2e_media_net`) — o name curto do compose não vale na API do Docker
  - `SONARR_URL` e `TRANSMISSION_URL` também como `--executor-env`
  - **A key do Sonarr NÃO pode entrar no repo**: ela vem do ambiente do host / `.env`
    (documentar no README, sem value).

## Verificação

- `bash -n` nos shell, `python3 -m py_compile` nos .py, `cargo test` + `cargo build --release` no hub.
- Test local dos commands portados: rodar com um `WEBHOOK_BUS_EVENT` falso e as URLs apontando
  pra um mock (não precisa de Docker pra isso).
- NÃO mexer em nada fora de `/home/ravi/projects/webhook-bus` e `/home/ravi/projects/media-stack`.
