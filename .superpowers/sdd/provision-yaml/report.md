# Report — frente provision-yaml (Task 5, manifesto declarativo)

Spec: `docs/superpowers/specs/2026-12-13-provision-yaml.md`. Base `4bbd9b3`, branch `feat/provision-yaml`. Sem push/merge/deploy; sem cargo/docker por restrição do operador; único escritor nesta worktree.

## Entregue

- `provision.yaml` (novo): `schema: provision/v1`; inputs exatamente `media_dir` (default `$cwd`), `product` (`anideck|plex|jellyfin`, default `anideck`, sem `headless` no texto inteiro), `lan_domain` opcional, `plex_claim` segredo declarado sem valor/default; perfis `anideck`/`plex`/`jellyfin` (plex exige `requires_secret: plex_claim`); `execution` per-run com `project_name: media-stack-{run_id}`, portas preferidas 80/32560 com fallback `next-free`, teardown habilitado por run; environments `local` (sem valores de produção) e `anime2` (`stack_dir: /opt/stacks/anime2`, `project_name: anime2`); stages `provision`/`sync-stack`/`verify` como ações builtin `provision_stack`/`sync_stack`/`verify_stack` com os timeouts atuais.
- `nerv.json` enxuto: removidos os inputs `NGINX_HTTP_PORT`, `NGINX_ALT_PORT`, `NAME_PREFIX`, `COMPOSE_PROJECT_NAME`, `STACK_DIR` (ausentes do arquivo inteiro, inclusive envs das etapas); mantidos namespace/slug/name, `executor_source` verbatim e timeouts `1800000/900000/300000`; estágios agora declaram `action` builtin em vez de `command` (com `docker: true` preservado); opção `STACK` renomeada de `headless` para `anideck` (default idem); bloco `environments` removido do `nerv.json` (valores de produção só no `provision.yaml`), junto com `PIPELINE_RESTART_SCRIPT`/`PIPELINE_STACK_RENDER_ARGS` das envs do sync.
- `scripts/tests/provision-yaml.test.sh` (novo): contrato shell+python (yaml.safe_load + json) com asserções positivas e negativas sobre os dois arquivos.

## Medido (executado nesta sessão)

- RED antes dos arquivos: `bash -n scripts/tests/provision-yaml.test.sh` exit 0; `bash scripts/tests/provision-yaml.test.sh` exit 1, `CHECKS=39 FAILS=25` (manifesto ausente, 5 inputs derivados presentes, estágios sem ação builtin).
- GREEN depois: `bash scripts/tests/provision-yaml.test.sh` exit 0, `CHECKS=40 FAILS=0` (o +1 é o check de parse do YAML, só contado quando o arquivo existe); `python3 -m json.tool nerv.json` exit 0; `yaml.safe_load(provision.yaml)` exit 0.
- `git diff --check` exit 0. Nenhum `.sh` de provisionamento tocado; o único `.sh` novo é o teste, com `bash -n` limpo. Rust/docker não foram executados, conforme a restrição do operador.

## Concerns para o integrador

- O valor `schema: provision/v1` e os campos de perfil (`media_server`, `anime`, `requires_secret`) são a declaração desta frente: plano/desenho no nervature não fixam exemplo literal, então a frente Rust da Task 1 deve alinhar o parser a este manifesto (ou o gestor ajusta aqui).
- `project_name: anime2` vem do default `DEPLOY_PROJECT` dos scripts atuais de verify/restart; conferir na integração.
- Os scripts legados ainda esperam `STACK=headless`; o manifesto novo expõe `anideck` e o fallback shell não foi tocado (ban-list) — o dispatch builtin precisa consumir `anideck` antes de aposentar o fallback.
- A remoção de `PIPELINE_RESTART_SCRIPT`/`PIPELINE_STACK_RENDER_ARGS` pressupõe que a ação builtin `sync_stack` assuma restart/render; se a Task 6 não cobrir, o gestor decide se voltam como env de etapa.
