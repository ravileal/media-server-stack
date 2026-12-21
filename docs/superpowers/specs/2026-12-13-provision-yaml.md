# Spec 2/2 — manifesto declarativo do media-stack (Task 5)

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

Base: `4bbd9b3` (branch `feat/provision-yaml`, worktree `/home/ravi/projects/.worktrees/media-provision-yaml`). Desenho/plano vivem no repo nervature (`docs/superpowers/plans/2026-12-13-provision-engine.md`, Task 5); os nomes de ações builtin são `provision_stack`, `sync_stack`, `verify_stack`.

## Restrição desta rodada (operador)

Codar sem compilar e sem testar o motor Rust: NÃO rode `cargo`/`docker`/suíte Rust. O teste de contrato deste spec é shell+python sobre YAML/JSON — rode só ele e `bash -n` se tocar `.sh` (não deve tocar). Nada de deploy.

## Contrato

Criar `provision.yaml` na raiz declarando exatamente: inputs `media_dir` (default `$cwd`), `product` (`anideck|plex|jellyfin`, default `anideck`, sem `headless`), `lan_domain` opcional, `plex_claim` como segredo declarado sem valor; perfis por produto; política de execução per-run (`project_name: media-stack-{run_id}`, portas preferidas 80/32560 com fallback next-free, teardown); environments `local` e `anime2` (valores de produção só aqui); stages como ações builtin nomeadas. Enxugar `nerv.json`: remover como inputs do usuário `NGINX_HTTP_PORT`, `NGINX_ALT_PORT`, `NAME_PREFIX`, `COMPOSE_PROJECT_NAME` e `STACK_DIR`, mantendo identidade da pipeline, `executor_source` e os três estágios apontando para as ações builtin.

## Owner paths

- `provision.yaml` (novo, raiz)
- `nerv.json`
- `scripts/tests/provision-yaml.test.sh` (novo)
- `TODO.md`, `.superpowers/sdd/provision-yaml/report.md`

## Ban-list

- Não tocar nervature, `.sh` de provisionamento, `/opt/stacks`, `.env`, tokens nem imagens `hub-executor:*`.
- Nenhum valor de segredo, porta final ou nome gerado no repo; nenhum comando shell no YAML.
- Sem push/merge/deploy; não despachar subagents.

## Critério de aceite

1. `provision.yaml` e `nerv.json` nos contratos acima; nenhum input derivado restando no `nerv.json`.
2. Teste de contrato escrito e executado (shell+python) com contagens medidas; `python3 -m json.tool nerv.json` válido.
3. `git diff --check` limpo; commit único com paths explícitos; report com o que foi realmente executado.
