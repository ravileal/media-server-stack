# Spec 46 — Guarda de configuracao e verificacao pos-boot dos subscribers do AniDeck

Worktree: `/home/ravi/projects/.worktrees/media-stack-anime-guard` (branch `fix/anime-events-guard`).

## Contexto

Um deploy/boot do hub aplicou um `events.json` renderizado sem os subscribers do fluxo anime (`airing.scan`/`anideck-airing`, `download.completed`/`anideck-api`, `torrent.watchdog.tick`/`anideck-watchdog`). Como o hub sobe com `--config-prune`, isso aposentou os subscribers. O reconciliador do nervature (corrigido em paralelo) passara a reativar subscriber declarado, mas o deploy nao pode instalar um `events.json` sem esses subscribers quando o stack esta em modo anime.

## Requisitos

1. Em `executor/scripts/pipeline-sync-stack.sh`, antes de construir a imagem do executor ou chamar o restart do hub, validar o `events.json` efetivo em `$STACK_DIR/events.json` quando o stack estiver em modo anime:
   - modo anime = `$STACK_DIR/.env` contendo linha `ANIME=1` (ou `PIPELINE_STACK_RENDER_ARGS` contendo `--anime`);
   - exigir JSON valido com objeto `topics`;
   - exigir os pares:
     - topico `airing.scan` com subscriber `anideck-airing`;
     - topico `download.completed` com subscriber `anideck-api`;
     - topico `torrent.watchdog.tick` com subscriber `anideck-watchdog`;
   - cada subscriber exigido deve ter `kind == "webhook"` e `url` nao vazia apontando para o host/service `anideck` (ou pelo menos URL nao vazia; escolher validacao firme e testavel);
   - se faltar/for invalido: logar erro claro com topico/subscriber faltante em stderr e sair com codigo diferente de zero ANTES de docker build/restart.
   - Quando nao for modo anime (ex.: `ANIME=0` ou `.env` inexistente e sem `--anime`), a guarda nao bloqueia os fixtures atuais.
2. Corrigir o default de `render_args` em `pipeline-sync-stack.sh` para usar o nome atual `--with anideck` (em vez de `--with anime-tracker`) e nomes atuais de pipeline coerentes com o `scripts/events.json` atual; nao quebrar o override `PIPELINE_STACK_RENDER_ARGS`.
3. Verificacao pos-boot no caminho de producao (apos `pipeline-restart-hub.sh` retornar 0, substituindo o `exec` por execucao normal que propaga o exit code):
   - suportar `PIPELINE_CURL` (default `curl`);
   - chamar `GET <base>/topics`, onde `<base>` e derivado de `HUB_HEALTH_URL` (default `http://anime2-hub:8095/health`, removendo sufixo `/health`);
   - validar em JSON que TODO subscriber declarado em `$STACK_DIR/events.json` (todos os topicos/subscribers presentes, nao so anime) existe no mesmo topico na resposta com `active == 1`;
   - em falha de rede/JSON ou subscriber ausente/inativo: logar nomes em stderr e sair 1.
   - nao imprimir segredos nem respostas brutas grandes.
4. Testes em `executor/tests/pipeline-sync-stack.test.sh` (e ajustar outros testes que chamem o script se necessario):
   - fixture atual continua passando com um events.json minimo realista e stub de `PIPELINE_CURL` respondendo `/topics` com todos ativos;
   - caso novo: ANIME=1 com events.json faltando `torrent.watchdog.tick`/`anideck-watchdog` -> exit != 0, stderr nomeia o faltante, `docker build` NAO roda, `restart-stub` NAO e chamado;
   - caso novo: ANIME=1 com events.json completo, restart roda, mas `/topics` devolve `anideck-watchdog` com `active=0` -> exit 1, stderr nomeia o inativo;
   - caso novo ou existente cobrindo `ANIME=0`/sem `.env`: guarda nao bloqueia.
   - rodar tambem os testes que invocam `pipeline-sync-stack.sh` (grep em `executor/tests`), e `bash -n executor/scripts/pipeline-sync-stack.sh`.

## Owner paths

- `executor/scripts/pipeline-sync-stack.sh`
- `executor/tests/pipeline-sync-stack.test.sh`
- outros testes em `executor/tests/` apenas se o novo contrato os afetar
- `TODO.md` (plano com status)
- `spec/46-anime-events-guard.md` (resultado/provas)

## Definicao de pronto

- Testes novos falham antes do fix e passam depois; anotar prova.
- `bash executor/tests/pipeline-sync-stack.test.sh` verde (contagem completa), testes correlatos verdes.
- `bash -n executor/scripts/pipeline-sync-stack.sh` e `git diff --check` limpos.
- Commit unico com caminhos explicitos na branch da worktree, mensagem convencional (ex.: `fix(sync): guard anime events subscribers before and after hub restart`).
- Atualizar `TODO.md` e spec com provas; NAO fazer push, merge nem deploy. Avisar gestor com arquivos/testes/hash.

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de comecar.

## Resultado / provas

- RED antes do fix (testes adicionados primeiro): `bash executor/tests/pipeline-sync-stack.test.sh` 66 checks, 25 failures; `pipeline-sync-local.test.sh` 17 checks, 1 failed; `pipeline-writable-root.test.sh` 8 checks, 1 failed.
- GREEN depois do fix:
  - `bash executor/tests/pipeline-sync-stack.test.sh` — 66 checks, 0 failures (fixture realista com `PIPELINE_CURL` stub; ANIME=1 faltando `torrent.watchdog.tick`/`anideck-watchdog` sai != 0 e nao roda build/restart; ANIME=1 com `anideck-watchdog` `active=0` sai 1 nomeando o inativo; ANIME=1 completo ativo exit 0; webhook invalido/JSON sem topics bloqueados antes de docker; ANIME=0 e sem `.env` nao bloqueiam; override `PIPELINE_STACK_RENDER_ARGS` com `--anime` preservado e guarda ativa; assinante ausente, falha de rede e JSON invalido no `/topics` saem 1 sem imprimir resposta bruta).
  - `bash executor/tests/pipeline-sync-local.test.sh` — 17 checks, 0 failed (pos-boot `/topics` derivado de `HUB_HEALTH_URL` consultado no caminho anime2).
  - `bash executor/tests/pipeline-writable-root.test.sh` — 8 checks, 0 failed (events.json promovido valido + pos-boot `/topics`).
- Render real com o default novo: `python3 scripts/events-render.py scripts/events.json <tmp> --stack headless --with translator --with anideck --anime --without sonarr --deploy --pipelines anideck,media-stack,event-hub,anideck-release,liveplay-release,nervature-release,nervature-packages-release` gerou os 3 pares exigidos (`anideck-airing`/`anideck-api`/`anideck-watchdog`, `kind=webhook`, URLs `http://anideck:8481/...`) e os pipelines atuais.
- `bash -n` limpo em `executor/scripts/pipeline-sync-stack.sh`, `executor/tests/pipeline-sync-stack.test.sh`, `executor/tests/pipeline-sync-local.test.sh`, `executor/tests/pipeline-writable-root.test.sh`; `git diff --check` limpo.
- Sem push/merge/deploy.
