# Spec 03 — revisão independente da remoção Sablier

Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Tipo: reviewer separado, read-only. Não edite, não commite, não crie/derrube container.

## Contrato

Auditar como evidência, não como alegação, a remoção do Sablier em `feat/sablier-migration` e o fluxo efêmero do nerv. Veredito por item de aceite, citando `arquivo:linha` e números medidos por você.

## Owner paths (somente leitura)

- Worktree `/home/ravi/projects/.worktrees/media-stack-sablier`.
- `spec/01`, `spec/02`, `TODO.md`, `git show --stat`, `git diff main...HEAD`.
- `/opt/stacks/anime2/**` e hub do anime2 somente leitura para a prova viva.
- Saídas de `grep`, `bash -n`, `node --check`, `docker compose config`, curls.

## Critério de aceite

1. Nenhuma referência ativa a Sablier em setup/compose/scripts/docs/testes; só histórico (`BACKLOG.md`/specs) e a guarda de erro podem citar.
2. `SABLIER=1` no ambiente e no `.env` falha com exit não-zero e mensagem clara; `SABLIER=0`/ausente passa — reproduza em cópia descartável, sem tocar o stack vivo.
3. `setup.sh` sem prompt/chave/override/render/build WASM; nenhuma criação de `nginx/nginx.sablier.conf`.
4. Artefatos Sablier apagados; nenhuma referência a eles; os dois arquivos pendentes do outro agente (`executor/scripts/pipeline-build.sh`, `pipeline-sync-stack.sh`) intactos.
5. `docker compose config` das variantes base/headless/anime/jellyfin sem erro e sem `sablier`; `bash -n` e `node --check` nos arquivos alterados.
6. Prova viva (você mesmo): serviço `anime-tracker` em `idle`; request ao gate `anime2.localhost` → 503 "Starting…" com `retry-after`; depois `running` e HTTP 200; `sleep` devolve `idle`; contagem de containers (`docker ps -a` e running) igual antes/depois, sem container novo.
7. Gate: registrar o que foi possível rodar sem violar a ban-list; se o `ci-local`/e2e completo exigir containers/sudo, declarar como bloqueio nomeado, não como verde.
8. `TODO.md` com status coerente com a evidência; veredito final.

## Formato de saída

Tabela item → PASS/FAIL → evidência (`arquivo:linha`, comando/número); veredito final de uma linha.
