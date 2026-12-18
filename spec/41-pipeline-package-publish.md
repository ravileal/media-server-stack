# 41 — Publicação de pacotes das distros pela pipeline (F1.1/F2.4)

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar. Contexto
normativo: `/home/ravi/projects/specs/media-stack/pipeline-rollout-plan.md`
(revisão 6) e `/home/ravi/projects/specs/media-stack/pipeline-publish-contract.md`
(seções 1.7 e 3.2). Nesta worktree/branch `feat/pipeline-package-publish`
implemente os scripts de pipeline (em `executor/scripts/` ou local definido no
contrato) para pacotes Arch/APT/APK/RPM do nervature:
- `pipeline-package-build.sh`: checkout/versão de release em diretório
  temporário, build `cargo build --release --locked`, aplica versão da release
  sem sujar fonte, gera `nerv-linux-x86_64.tar.gz` + `SHA256SUMS-linux-x86_64.txt`
  e os 4 pacotes via nfpm (`VERSION=<versão>`), smoke local de instalação.
- `pipeline-package-publish.sh`: monta layout `apt/`, `rpm/`, `apk/`, `pacman/`
  + `index.html`; SHA256 obrigatório dos 4 artefatos + índices; valida tree
  local; registra commit anterior do `gh-pages` como backup; commit normal (não
  force_orphan), `git push` HTTPS com `GITHUB_TOKEN` do hub via header
  `http.extraheader` (nunca URL/argv/log), smoke pós-push pela URL do repo e
  rollback force-push ao commit anterior em falha; pré-release não altera
  índice estável; estável promove após smoke verde.
- `pipeline-package-prune.sh` (F2.4): após verde remove versões antigas dos 4
  formatos, mantém só a mais recente publicada, blocos de referência em uso,
  lista removidos, commit/push do tree limpo.
- testes/verificação locais (negativo de SHA256 errado, índice faltando,
  pré-release não mexe estável, rollback restaura commit anterior, prune bloqueia
  referência em uso). Pode usar containers/ferramentas locais; não publicar de
  verdade em `gh-pages`/registry no teste (simular com repo git bare/fake).
- Não alterar `pipeline-build.sh`, `deploy.sh`, `events.json`, `setup.sh` nem
  compose (outra frente). Commit explícito na branch, sem push/merge/deploy.
  BAN-LIST: `git add -A`, token em argv/URL/log, force_orphan irreversível,
  `/opt/stacks`, remover releases reais.
