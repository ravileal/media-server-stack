# Spec — perfis Plex/Jellyfin no manifesto + E2E por flavor

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `c2e76cf` (branch `feat/provision-profiles`, worktree `/home/ravi/projects/.worktrees/media-provision-profiles`). Frente irmã no nervature (engine) consome exatamente estes campos — não mude nomes sem alinhar com ela.

## Contrato

1. **`provision.yaml`:** declarar por perfil os campos que o engine genérico consome:
   - `compose_files`: lista base ordenada SEM overlays de vpn/nginx-conf —
     anideck: `[docker-compose.yml, docker-compose.headless.yml, docker-compose.hub.yml, docker-compose.anime.yml]`;
     plex: `[docker-compose.yml, docker-compose.hub.yml]`;
     jellyfin: `[docker-compose.yml, docker-compose.jellyfin.yml, docker-compose.hub.yml]`.
     (O engine acrescenta os overlays de vpn quando habilitada e `docker-compose.nginx-conf.yml` sempre por último — regra do engine, não declarar aqui.)
   - `stack_flavor`: `headless` (anideck), `plex`, `jellyfin` — valor do `--stack` no render de events.
   - `nginx_base`: `nginx/nginx.conf` (anideck/plex), `nginx/nginx.conf.jellyfin` (jellyfin).
   Manter `media_server`, `anime`, `requires_secret` atuais. Nenhum segredo/valor de runtime no arquivo.
2. **Lane E2E por flavor:** `scripts/e2e-provision.sh` aceita o flavor (`E2E_FLAVOR=anideck|plex|jellyfin`, default anideck) e executa a cadeia de renders DAQUELE flavor: events com `--stack` certo (+`--anime` só anideck), nginx com base/headless do flavor, settings do transmission, warp; lista pinada de binds POR FLAVOR (derivada do fileset declarado no manifesto, com tipos); `docker compose config -q` com o fileset do flavor. `E2E_REAL_UP=1` segue opt-in com teardown (não executar nesta rodada salvo se couber provado).
3. **Contrato:** `scripts/tests/provision-yaml.test.sh` passa a exigir os três campos por perfil com igualdade exata das listas/valores acima; `scripts/tests/provision-e2e.test.sh` ganha casos por flavor (binds pinados de cada um, recusa de flavor inválido nomeada).

## Owner paths

- `provision.yaml`
- `scripts/e2e-provision.sh`, `scripts/e2e-provision-guard.sh` (só se precisar)
- `scripts/tests/provision-yaml.test.sh`, `scripts/tests/provision-e2e.test.sh`
- `TODO.md`, `.superpowers/sdd/provision-profiles/report.md`

## Ban-list

- Sem push/merge/publish/deploy; não tocar nervature (leitura apenas), `setup.sh` e `.sh` de provisionamento (leitura apenas).
- Nada de `/opt/stacks`, projeto `anime2`, portas de produção ou mídia real; tudo em temp descartável com teardown.
- Não despachar subagents.

## Aceite

- Contrato do manifesto e da lane verdes medidos (exit/contagens), incluindo os três flavors no modo config-only e RED nomeado (flavor inválido; bind removido do fileset esperado).
- `python3 -m json.tool nerv.json` válido se `nerv.json` for tocado (preferência: não tocar).
- Commit(s) com paths explícitos; report com o medido e o que ficou opt-in/não executado nomeadamente.
