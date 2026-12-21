# Relatório — Spec 20: retirar os containers mDNS do media-stack

Commit: `a5439ea` (`refactor(mdns): retire legacy publisher path`), branch `develop`, sem push/merge/deploy.

## Arquivos removidos/alterados

- `docker-compose.mdns.yml` — removido (24 linhas; serviço `mdns`, `network_mode: host`, D-Bus).
- `mdns/Dockerfile` e `mdns/publish.sh` — removidos (5 + 71 linhas); diretório `mdns/` vazio excluído.
- `setup.sh` — 216 linhas a menos: prompt/flag `MDNS`, default `MDNS:1`, render do override no `COMPOSE_F`, derivação de `MDNS_NAMES`, sufixo automático (`mdns_pick_suffix`, `MDNS_SUFFIX*`), chaves no `.env`, avisos de colisão com `avahi-publish-subdomains` e os dois echos de status. `LAN_DOMAIN`, `DNS` e o render de LAN/VPN continuam.
- `scripts/check-external-ffmpeg.sh` — removido `MDNS=0` da invocação do setup no teste de re-run.
- `README.md` — seção de nomes de LAN agora documenta que o bloco `mdns` do `scripts/events.json` é publicado pelo hub nervature; menção a `MDNS_NAMES` no bloco do player atualizada.
- `.env.example` — nenhuma ocorrência de `MDNS` existia (verificado antes da edição); nada a remover.
- `scripts/e2e-estado.sh`, `scripts/e2e-rerun.sh` — zero referências a `mdns`/`MDNS` (grep); não alterados. `scripts/e2e-sablier.sh` não existe.
- `TODO.md` — frente registrada com status.

## Provas executadas

- `bash -n setup.sh` e `bash -n scripts/check-external-ffmpeg.sh` — exit 0.
- `python3 -m json.tool scripts/events.json` — exit 0 (arquivo intocado).
- `grep -Rni 'mdns' setup.sh .env.example docker-compose*.yml scripts/*.sh README.md` — restam só comentários explicativos de comportamento mDNS (VPN em `setup.sh`/`.env.example`, racional do `dns` em `docker-compose.dns.yml`) e as novas linhas do README dizendo que o hub gerencia; nenhuma referência ao publisher antigo (`docker-compose.mdns.yml`, `MDNS_NAMES`, `MDNS_SUFFIX`, `MDNS=`, `avahi-publish-subdomains`).
- `python3 scripts/events-render.py scripts/events.json /tmp/opencode/events-headless-final.json --stack headless` — exit 0; bloco `mdns` preservado com 16 nomes, `domain=ravipc-cachy.local`, `address=192.168.1.12`, `enabled=true`.
- Teste de config antiga em cópia limpa (`/tmp/opencode/f20-setup-test`, `docker` stub, `STACK=plex --yes --no-up`):
  - `.env` novo: rc=0, sem chaves `MDNS*`, `COMPOSE_FILE=docker-compose.yml:docker-compose.nginx-conf.yml` (sem override), saída do setup sem menção a `mdns`.
  - `.env` semeado com `MDNS=1`, `MDNS_NAMES=plex sonarr`, `MDNS_SUFFIX=2`, `MDNS_SUFFIX_AUTO=1`: rc=0, chaves legadas não persistem e o override não volta.
- `git diff --check` — exit 0.

## Riscos e pendências

- `LAN_DOMAIN_SUFFIX` não é mais exportado pelo setup (a fonte era o sufixo do publisher). `scripts/lan-domain-render.py` ainda aceita a variável do ambiente, então stack secundário pode exportá-la manualmente; os nomes publicados passam a ser responsabilidade da lista fixa do `events.json` do hub.
- Bug pré-existente fora do escopo: com `HUB=0` o heredoc do `.env` referencia `PIPELINE_FLAVORS` sem default (linha do `.env`), e o setup morre em `unbound variable`; o teste usou `PIPELINE_FLAVORS` no ambiente. Não corrigido por não ser owner path desta frente.
- Comentário antigo em `scripts/player-render-conf.py:10` ainda cita `MDNS_NAMES`; arquivo fora dos owner paths e sem efeito funcional, não alterado.
- `TODO.md` substitui o conteúdo multi-frente que já estava modificado na árvore antes desta frente (trabalho do gestor), agora versionado neste commit.
- WIP alheios preservados: `executor/scripts/pipeline-build.sh` e `executor/scripts/pipeline-sync-stack.sh` seguem modificados e não commitados; `scripts/events.json` intocado.
