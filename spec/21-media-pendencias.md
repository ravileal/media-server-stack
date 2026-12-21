Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# Spec 21 — pendências operacionais do mDNS gerenciado

## Contexto
mDNS agora é publicado pelo hub nervature via bloco `mdns` de `scripts/events.json`. A frente 20 removeu o publisher antigo. Restam quatro pontos operacionais levantados pela revisão final, com causas já investigadas (somente leitura).

## Owner paths (editar somente estes)
- `setup.sh`
- `nginx/nginx.conf`
- `BACKLOG.md`
- `TODO.md`
- `spec/21-media-pendencias-report.md` (criar)

## Ban list
Não tocar `executor/scripts/pipeline-build.sh`, `executor/scripts/pipeline-sync-stack.sh` (WIP alheios), `scripts/events.json`, hubs, stacks, host, nginx.generated.conf. Sem push/merge/deploy. Um escritor por worktree.

## Item 1 — `LAN_DOMAIN_SUFFIX`
Causa: `scripts/lan-domain-render.py:40,49` lê `LAN_DOMAIN_SUFFIX`, mas `setup.sh` deixou de exportá-lo quando o publisher antigo foi removido. `NAME_PREFIX` hoje só isola containers/aliases. Nomes `plex2` vêm da lista fixa do hub (`scripts/events.json:276-297`), não do render.
Correção mínima: derivar `LAN_DOMAIN_SUFFIX` de `NAME_PREFIX` (`anime2-` → `2`) imediatamente antes da chamada ao render em `setup.sh:1484-1486` e exportar. Não reintroduzir avahi nem sondagem.
Teste (RED antes): com `NAME_PREFIX=anime2-`, o trecho do setup deve produzir `LAN_DOMAIN_SUFFIX=2`; sem prefixo, vazio. Medir com execução controlada/cópia, não em produção.

## Item 2 — `PIPELINE_FLAVORS` com `HUB=0`
Causa: `set -euo pipefail` em `setup.sh:16`; default/export da variável vive dentro de `if [ "$HUB" = "1" ]` (`:620-651`), mas o heredoc do `.env` (`:1333`) sempre expande em `:1397`. Reproduzido: `unset PIPELINE_FLAVORS; bash -u ...` → `unbound variable`, exit 127.
Correção mínima: mover a leitura do `.env` + default para fora do bloco `HUB=1`, antes do heredoc; alternativa de uma linha: `${PIPELINE_FLAVORS:-anime-tracker,media-stack,event-hub}` em `:1397`.
Teste (RED antes): `HUB=0` com `PIPELINE_FLAVORS` unset deve concluir o trecho do `.env` sem erro e com o valor default; medir com bash -u em cópia.

## Item 3 — texto obsoleto do avahi
Causa: `nginx/nginx.conf:11-13` descreve nomes via avahi do host; é comentário vivo que propaga para `nginx.generated.conf`. `BACKLOG.md:789-793,2319` é histórico.
Correção: atualizar só o comentário em `nginx.conf:11-13` para apontar o bloco `mdns` do `scripts/events.json` publicado pelo hub. Em `BACKLOG.md`, **não reescrever entradas antigas**; acrescentar nota datada (2026-12-11) dizendo que o caminho antigo foi retirado e o dono agora é o hub.
Teste: `git diff` mostra só o comentário novo + nota nova; histórico intacto.

## Item 4 — `events.json` do stack
Causa: o arquivo de produção é um **render**, não cópia. `pipeline-sync-stack.sh:100-104` e `setup.sh:621,655` já renderizam via `events-render.py`. O diff real contra um render fresco são só duas descrições (`15 s` vs `3 s`), sem divergência funcional. Copiar o cru reintroduziria subscribers impossíveis (`plex-refresh`, `jellyfin-refresh`, `license-br`, ...) e perderia o producer `transmission`.
Correção: **não copiar cru**. Registrar em `TODO.md`/`spec/21-...-report.md` o comando correto de render para a próxima janela, com `--stack headless --with translator --with anime-tracker --anime --without sonarr --deploy --pipelines anime-tracker,media-stack,event-hub`, seguido de restart do hub. Nenhuma mudança em `scripts/events.json` ou no arquivo do stack.

## Ordem e verificação
- Para cada item: escrever teste/asserção que falha antes, aplicar correção mínima, medir de novo.
- `bash -n setup.sh`, `python3 -m py_compile scripts/player-render-conf.py`, `python3 -m json.tool scripts/events.json`, `git diff --check`.
- Atualizar `TODO.md` na mesma ação; itens `done` só com prova medida.
- Commit único com paths explíticos: `fix(mdns): close operational pendencies`. Sem push.
