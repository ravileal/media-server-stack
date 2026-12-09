# Spec 02 — remover Sablier e deixar SABLIER=1 explícito

Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Tipo: executor, único escritor nesta worktree. Não editar os arquivos pendentes do outro agente.

## Contrato

Remover o caminho Sablier do media-stack, porque o fluxo efêmero do nerv já cobre o caso (gate 9381, idle 900 s, página "Starting…"). `SABLIER=1` não pode mais ativar um caminho silencioso: deve falhar com mensagem clara apontando o fluxo efêmero.

Discovery em `spec/01-sablier-discovery.md`; use os `arquivo:linha` de lá.

## Owner paths (escrita permitida)

- `setup.sh` (flag, prompt, guarda, compose, `.env`, cadeia nginx-conf, build WASM, log, comentários)
- `docker-compose.sablier.yml` (apagar)
- `nginx-wasm/` (apagar — só era consumido pelo compose Sablier)
- `scripts/sablier-render-conf.py` (apagar)
- `scripts/e2e-sablier.sh` (apagar)
- `scripts/e2e-estado.sh`, `scripts/e2e-rerun.sh`, `scripts/e2e-tc.mjs`, `scripts/check-external-ffmpeg.sh`, `scripts/journey-lib/env.mjs`
- `docker-compose.nginx-conf.yml`
- `README.md`, `.env.example`, `TODO.md`

## Ban-list

- NÃO editar `executor/scripts/pipeline-build.sh` nem `executor/scripts/pipeline-sync-stack.sh`.
- Não tocar `src` do nervature, `mdns/docker-compose.mdns.yml`, gate SSE (`ephemeral.rs`), chat, pipelines ou imagem dos hubs.
- Não criar/destruir containers; não rodar setup contra stack vivo; sem push/merge.
- Não apagar `BACKLOG.md` (histórico); pode manter menções lá, mas não contam como referência ativa.

## Critério de aceite

1. `grep -rniI sablier . --exclude-dir=.git --exclude=BACKLOG.md` não retorna referência ativa em setup/compose/scripts/docs/testes.
2. `SABLIER=1` (ambiente ou `.env`) falha com mensagem explícita e exit não-zero; `SABLIER=0`/ausente funciona normalmente. Teste reproduzível em cópia descartável ou função do setup, sem tocar o stack vivo.
3. `setup.sh` não pergunta nem grava mais `SABLIER`; não adiciona `docker-compose.sablier.yml`; não gera `nginx/nginx.sablier.conf`; não constrói nginx WASM.
4. Artefatos removidos: compose, renderer, e2e, `nginx-wasm/`; nenhuma referência aos arquivos apagados.
5. Cadeia `docker-compose.nginx-conf.yml` só descreve `nginx.generated.conf`; `docker compose config` das variantes principais (base/headless/anime) resolve sem erro e sem `sablier`.
6. `bash -n` nos `.sh` alterados, `node --check` nos `.mjs`, e as suítes de e2e que dependiam de Sablier deixam de referenciá-lo; rode o harness local disponível (`scripts/e2e-rerun.sh` ou subconjunto documentado) e reporte números reais.
7. `TODO.md` com status atualizado; diff sem tocar os dois arquivos pendentes do outro agente.
8. Relatório curto: arquivos mudados, diff --stat, comandos/saídas, riscos.

## Formato de saída

Curto: arquivos removidos/alterados, prova do erro `SABLIER=1`, comandos de validação com números, diff stat e riscos.
