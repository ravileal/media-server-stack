Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# Spec 20 — retirar os containers mDNS do media-stack

## Contexto
O hub nervature passou a publicar os 16 registros A `.local` (branch `feat/mdns-hub-managed`, imagem `nervature:local` com `avahi-utils`, D-Bus montado no `anime2-hub`). Os containers `mdns` e `dt-ab-mdns` foram parados no anime2; `avahi-resolve` confirmou 16/16 nomes apontando para `192.168.1.12`. A config versionada `scripts/events.json` já tem o bloco `mdns` (commit `ddd413f`).

## Objetivo
Remover do media-stack o caminho antigo de publicação mDNS para que um `up` futuro não recrie publishers concorrentes.

## Owner paths (editar somente estes)
- `docker-compose.mdns.yml` — excluir.
- `mdns/publish.sh` e diretório `mdns/` — excluir.
- `setup.sh` — remover prompt/flag `MDNS`, default e render do override; manter `LAN_DOMAIN` e o que o hub usa.
- `.env.example` — remover `MDNS` e variáveis relacionadas.
- `scripts/e2e-estado.sh`, `scripts/e2e-rerun.sh`, `scripts/e2e-sablier.sh` (se existir) e `scripts/check-external-ffmpeg.sh` — remover ramos `MDNS`/publisher.
- `README.md` — documentar que mDNS agora é gerenciado pelo hub.
- `TODO.md` — registrar a frente com status e prova.

## Ban list
Não tocar `executor/scripts/pipeline-build.sh`, `executor/scripts/pipeline-sync-stack.sh` (WIP alheios), `scripts/events.json` (já commitado), `nginx/nginx.conf` (contorno SSE), hubs/host/stacks em execução. Sem push/merge/deploy.

## Aceite
1. `grep -R -i 'mdns' setup.sh .env.example docker-compose*.yml scripts/*.sh README.md` sem referências ao caminho antigo (exceto documentação dizendo que é gerenciado pelo hub).
2. `bash -n` nos scripts alterados; `python3 -m json.tool scripts/events.json` ok.
3. `scripts/events-render.py` com flavor headless ainda preserva o bloco `mdns` (prova já medida na Task 3 do hub; revalidar).
4. Teste de config antiga: `setup.sh` com `.env` sem `MDNS` não cria override nem serviço mdns.

## Relato
Arquivos removidos/alterados, comandos e contagens, riscos. Sem push.
