# TASK: migrar licenca-br, prioriza-eps e import-progressivo para execução por comando

Os três scripts hoje são **hooks diretos** dentro do container do Sonarr. Aqui eles viram **comandos
do hub**: o hub cria um container descartável do `bus-executor`, roda o script com o evento no
ambiente, lê a saída e mata o container. Só depois disso a notification direta é removida (senão a
ação roda duas vezes).

Dois repos envolvidos: o hub em `/home/ravi/projects/webhook-bus` e a stack em
`/home/ravi/projects/media-stack`.

## A) Hub: passar ambiente do hub para o container do executor

No `/home/ravi/projects/webhook-bus`:

- Flag nova `--executor-env <NOME>` (repetível). Cada `NOME` é **repassado do ambiente do próprio
  hub** para o container do executor (mesmo contrato do `docker run -e NOME`: repassa o valor que o
  hub tem, não aceita `NOME=valor`). Nome sem valor no ambiente do hub → o aviso vai pro log e ele
  não é repassado (não pode derrubar a entrega).
- Essas variáveis entram na criação do container, junto com as `WEBHOOK_BUS_*`.
- Teste/verificação: `cargo test` e `cargo build --release` passando. Nada mais muda de contrato.

## B) Executor: imagem com as ferramentas + os 3 scripts portados

Em `/home/ravi/projects/media-stack/executor/`:

- `Dockerfile`: garantir `bash`, `curl` e `jq` na imagem (o runtime é `python:3.12-slim`).
- Portar os três scripts do Sonarr para `executor/scripts/` (nomes **sem extensão** ou com `.sh` —
  o runner já resolve `.py`/`.sh` pelo nome). Ler a fonte em `scripts/` deste repo e **preservar a
  lógica**; mudar só o que for necessário para rodar como comando:

  1. **Entrada**: o evento chega em `WEBHOOK_BUS_EVENTO` (JSON). Use os campos dele
     (`titulo`, `series_id`, `episodios`, `download_id`, `caminho`, `temporada`) em vez das
     variáveis `sonarr_*`.
  2. **APIs por env** (nunca fixas no código): `SONARR_URL` (ex.: `http://sonarr:8989`),
     `SONARR_API_KEY`, `TRANSMISSION_URL` (ex.: `http://transmission:9091/transmission/rpc`) e,
     opcionais, `TRANSMISSION_USER`/`TRANSMISSION_PASS` (vazios = sem auth).
  3. **Saída**: tudo em **stdout/stderr** (o hub captura e guarda em `tentativas.saida`); o log em
     arquivo sai. Terminar com **exit 0** em sucesso e **≠ 0** em falha (o hub retenta).
  4. **Sem background**: o container morre quando o comando retorna. O polling que hoje roda
     destacado tem que ser **síncrono**, e o `timeout_ms` do assinante cobre a espera.
  5. Idempotente: se a ação já foi feita, sai 0 com uma linha explicando (não é falha).

- `executor/README.md`: como adicionar um script e a lista das variáveis de ambiente esperadas.

## C) Stack: ligar os comandos e desligar os diretos

Em `/home/ravi/projects/media-stack`:

- `scripts/bus-provisionar.py`: ativar (**descomentar**) os assinantes de comando, com os nomes dos
  scripts e `timeout_ms` adequado:
  - `episodio.prioridade` → `prioriza-eps` (comando, 120000 ms)
  - `midia.adicionada` → `licenca-br` (comando, 120000 ms)
  - `arquivo.removido` → `limpar-residuo` (manter comentado — script não existe ainda)
  - `midia.importada` → **adicionar** `import-progressivo` (comando, **300000 ms**) — ele divide o
    tópico com os outros
- `scripts/sonarr-customize.py`: com `BUS=1`, **remover** as três notifications diretas
  (`Licença BR → Perfil`, `Prioriza Episodios (fila)`, `Import Progressivo (pack)`) e **não**
  instalar os scripts correspondentes no container do Sonarr. Com `BUS=0`, comportamento de hoje
  (instala os diretos). Idempotente, e o log diz o que removeu.
- `scripts/sonarr-bus-notify.sh`: o payload do **Grab** precisa incluir `series_id` (hoje não
  inclui) — os dois comandos de Grab usam esse campo. Manter os demais campos como estão.
- `docker-compose.bus.yml`: passar o ambiente para os comandos e a rede do executor:
  - `--executor-env SONARR_API_KEY` (e `TRANSMISSION_USER`/`TRANSMISSION_PASS` se existirem)
  - `--executor-rede` apontando para a **rede real** (env `BUS_EXECUTOR_REDE`, default
    `media_net`; no e2e é `e2e_media_net`) — o nome curto do compose não vale na API do Docker
  - `SONARR_URL` e `TRANSMISSION_URL` também como `--executor-env`
  - **A chave do Sonarr NÃO pode entrar no repo**: ela vem do ambiente do host / `.env`
    (documentar no README, sem valor).

## Verificação

- `bash -n` nos shell, `python3 -m py_compile` nos .py, `cargo test` + `cargo build --release` no hub.
- Teste local dos comandos portados: rodar com um `WEBHOOK_BUS_EVENTO` falso e as URLs apontando
  pra um mock (não precisa de Docker pra isso).
- NÃO mexer em nada fora de `/home/ravi/projects/webhook-bus` e `/home/ravi/projects/media-stack`.
