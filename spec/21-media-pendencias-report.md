# Relatório — Spec 21: pendências operacionais do mDNS gerenciado

Branch `fix/mdns-pendencias`, worktree `~/projects/.worktrees/media-stack-mdns-pendencias`.
Commit único: `fix(mdns): close operational pendencies`. Sem push/merge/deploy.

## Resultado por item

| Item | Status | Prova medida |
|---|---|---|
| 1 — `LAN_DOMAIN_SUFFIX` de `NAME_PREFIX` | done | RED/GREEN abaixo; `sonarr2.ravipc-cachy.local` presente com `anime2-`, ausente sem prefixo e com `e2e-` |
| 2 — `PIPELINE_FLAVORS` fora do `HUB=1` | done | RED `unbound variable` (rc=1) → GREEN rc=0 com default no `.env`, `HUB=0` e `HUB=1` |
| 3 — comentário do avahi + nota no BACKLOG | done | `git diff` só com o comentário novo e 10 linhas de nota datada; 0 deleções |
| 4 — `events.json` do stack | done | nada copiado; comando de render correto registrado e executado para `/tmp` (rc=0, JSON válido) |

## Item 1 — `LAN_DOMAIN_SUFFIX`

Correção em `setup.sh:1488-1496`, imediatamente antes do render `lan-domain-render.py`: deriva o
sufixo da sequência de dígitos no fim do `NAME_PREFIX` sem o traço (`anime2-` → `2`), com bash puro
(`${var%-}` + `${var##*[!0-9]}`), e exporta. Prefixo vazio ou sem dígitos (`e2e-`) → vazio.

Harness: cópia do repo em `/tmp/opencode/s21/repo` (nunca produção), `docker` stub, execução
`setup.sh --yes --no-up` com `HUB=0 STACK=plex LAN_DOMAIN=ravipc-cachy.local ANIME=0`.

- **RED** (antes): `NAME_PREFIX=anime2-` → rc=0, `nginx.generated.conf` com **1** `sonarr.ravipc-cachy.local`
  e **0** `sonarr2.`.
- **GREEN** (depois), três variantes com asserção positiva e negativa:
  - `NAME_PREFIX=anime2-` → rc=0, `sonarr2.` **1**, `sonarr.` puro **0** (também `plex2.` **1**).
  - `NAME_PREFIX=` (vazio) → rc=0, `sonarr2.` **0**, `sonarr.` puro **1**.
  - `NAME_PREFIX=e2e-` → rc=0, `sonarr2.` **0**, `sonarr.` puro **1**.

## Item 2 — `PIPELINE_FLAVORS` com `HUB=0`

Correção em `setup.sh:621-632`: a leitura do `.env` + default + `export` saiu do bloco
`if [ "$HUB" = "1" ]` e ficou antes do heredoc do `.env` (que sempre expande a variável). O bloco do
hub continua usando o valor para `--pipelines`.

Harness: mesmo `/tmp/opencode/s21/repo`, `HUB=0`, `PIPELINE_FLAVORS` ausente do ambiente
(`/usr/bin/env -u`), `DEPLOY_REGISTRY_USER`/`DEPLOY_REGISTRY_TOKEN` definidos para isolar a falha.

- **RED** (antes): `./setup.sh: line 1333: PIPELINE_FLAVORS: unbound variable`, rc=1.
- **GREEN** (depois): rc=0, sem stderr, `.env` com `PIPELINE_FLAVORS=anime-tracker,media-stack,event-hub`.
- Regressão do caminho ligado: `HUB=1` + variável unset → rc=0, mesmo default no `.env`,
  `events.json` renderizado e JSON válido.

## Item 3 — comentário obsoleto do avahi

- `nginx/nginx.conf:11-14`: comentário antigo (avahi do host / trocar hostname) trocado por 4 linhas
  que apontam o bloco `mdns` do `scripts/events.json`, publicado pelo hub nervature, e o render
  `lan-domain`. `grep -c avahi nginx/nginx.conf nginx/nginx.conf.jellyfin` → 0 e 0.
- `BACKLOG.md`: não reescrevi E10/E22; acrescentei no fim uma nota datada **2026-12-11** dizendo que
  o caminho antigo (avahi do host, `MDNS_NAMES`/`MDNS_SUFFIX*`, `docker-compose.mdns.yml`) foi
  retirado e o dono agora é o hub.
- Prova: `git diff --numstat` → `BACKLOG.md 10/0` e `nginx/nginx.conf 4/3`; histórico intacto
  (zero deleções no BACKLOG).

## Item 4 — `events.json` do stack (não copiar cru)

Nada foi copiado nem alterado em `scripts/events.json` ou no arquivo do stack. O arquivo de produção
é **render** (`pipeline-sync-stack.sh:100-104`, `setup.sh:621,655`). Comando registrado para a
próxima janela:

```
python3 scripts/events-render.py scripts/events.json events.json \
  --stack headless --with translator --with anime-tracker --anime --without sonarr \
  --deploy --pipelines anime-tracker,media-stack,event-hub
```

seguido de restart do hub. Prova do comando nesta árvore, com saída para `/tmp` (não para o stack):
rc=0, JSON válido, bloco `mdns` com 16 nomes e **9 subscribers impossíveis removidos**
(`plex-refresh`, `jellyfin-refresh`, `license-br`, `prioritize-episodes`, `progressive-import`, ...)
— o oposto do que uma cópia crua faria.

## Validação estática

- `bash -n setup.sh` → rc=0.
- `python3 -m py_compile scripts/player-render-conf.py` → ok.
- `python3 -m json.tool scripts/events.json` → ok.
- `git diff --check` → rc=0.

## Concerns

- O harness RED/GREEN vive em `/tmp/opencode/s21` (descartável) e não foi versionado: os owner paths
  da spec limitam a edição a `setup.sh`, `nginx/nginx.conf`, `BACKLOG.md`, `TODO.md` e este
  relatório, então não criei arquivo de teste novo em `scripts/tests/`. A repetição fica descrita
  pelos comandos acima.
- `nginx.generated.conf` não é versionado; a prova do item 1 é sobre o arquivo gerado na cópia.
- Nada foi executado no host/stack de produção e não houve restart do hub (ban list).
