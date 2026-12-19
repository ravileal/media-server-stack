# Spec 45 — Assinatura GPG/RSA dos pacotes e índices do nervature

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.
Desenho: `docs/superpowers/specs/2026-12-18-gpg-package-signing-design.md`.
Plano: `docs/superpowers/plans/2026-12-18-gpg-package-signing.md` (tasks GPG-0..8 em `TODO.md`).

## Contrato

- Worktree: `/home/ravi/projects/.worktrees/media-stack-gpg`, branch `feat/package-signing`; worktree irmã para o nervature: `/home/ravi/projects/.worktrees/nervature-gpg`, branch `feat/package-signing-keys`.
- Chaves reais geradas pelo gestor em `~/.config/nervature-release-secrets/`: GPG RSA-4096 sign-only (fingerprint `C15736F4DDC4BA2B38D8E3265779C88E23E83A59`, keyid `5779c88e23e83a59`, pública `nervature-5779c88e23e83a59.asc`) e RSA APK PKCS#1 tradicional cifrado (ID `e9744779da154175`, pública `nervature-apk-e9744779da154175.rsa.pub`). Privadas/passphrases só nesse diretório 0700/600 e no `.env` do hub; nunca em repo/git/log/argv/URL/artefato.
- Segredos viajam ao executor pelas envs `PIPELINE_PACKAGE_GPG_KEY_B64`, `PIPELINE_PACKAGE_GPG_PASSPHRASE`, `PIPELINE_PACKAGE_APK_KEY_B64`, `PIPELINE_PACKAGE_APK_PASSPHRASE`; a biblioteca única `executor/scripts/lib/pipeline-package-signing.sh` materializa em arquivo 600/temp GNUPGHOME 700 e limpa.
- `nfpm` assina deb/rpm/apk; GPG assina `Release` (InRelease+Release.gpg), `repomd.xml.asc`, pacotes/db/files do pacman; OpenSSL RSA/SHA1 assina `APKINDEX.tar.gz` no formato Alpine. Layout APK passa a `apk/x86_64/` (prerelease `apk/prerelease/<versão>/x86_64/`).
- Públicas versionadas em `keys/` do `gh-pages` e em `nervature/packaging/keys/`; `keys/` append-only, preservado pelo prune. `SHA256SUMS` cobre todos os arquivos regulares publicados incl. chaves/assinaturas.
- Publish stable em 2 fases (fase 1 artefatos+`.sig`pacman+`keys/`; fase 2 índices assinados+`index.html`+`SHA256SUMS`) e prerelease em 1 commit; smoke por URL instala nos 4 formatos com verificação assinada; falha pós-push faz rollback `force-with-lease` ao commit anterior. Prune re-assina índices, remove `.sig`/flat APK legado, preserva `keys/` e faz smoke pós-push com rollback.
- Nenhuma superfície pode aceitar `trusted=yes`, `gpgcheck=0`, `--allow-untrusted` ou `SigLevel = Never` no fluxo novo; nenhum segredo pode vazar.

## Owner paths por task (worktree media-stack)

- GPG-1 (lib/testes): `executor/scripts/lib/pipeline-package-signing.sh`, `executor/tests/pipeline-package-signing.test.sh`.
- GPG-2 (build): `executor/scripts/pipeline-package-build.sh`, `executor/scripts/lib/pipeline-package-lib.sh` (smoke/paths), `executor/tests/pipeline-package-build.test.sh`.
- GPG-3 (publish): `executor/scripts/pipeline-package-publish.sh`, `executor/scripts/lib/pipeline-package-lib.sh`, `executor/tests/pipeline-package-publish.test.sh`.
- GPG-4 (prune): `executor/scripts/pipeline-package-prune.sh`, `executor/tests/pipeline-package-prune.test.sh`.
- GPG-5 (config/docs): `executor/Dockerfile`, `scripts/events.json`, `docker-compose.hub.yml`, `setup.sh`, `executor/README.md`, `README.md`, `executor/tests/executor-image.test.sh`, `scripts/tests/pipeline-config-pins.test.sh`, `scripts/tests/compose-hub-env.test.sh`, `scripts/tests/setup-deps-flow.test.sh`.
- GPG-6 (nervature): worktree `~/projects/.worktrees/nervature-gpg`: `packaging/nfpm.yaml`, `packaging/keys/<públicas reais>`, `packaging/README.md`, `README.md`, `TODO.md`.
- GPG-7 (prova real): `executor/tests/pipeline-package-signing-real.test.sh`; imagem temporária `hub-executor:verify-gpg`, sem tocar `hub-executor:local`/`trace-95538a3`.
- GPG-8 (fechamento): suíte, reviewer final, `TODO.md`, specs em `~/projects/specs/media-stack`, relatório; commits locais explícitos.

## Ban-list

- Sem push/merge/deploy; sem tocar `/opt/stacks` (inclui `.env` do anime2), `hub-executor:local`, `hub-executor:trace-95538a3`, `nerv-sandbox`, stack sandbox ou chaves privadas fora de `~/.config/nervature-release-secrets/`.
- Sem `git add -A`; sem reescrever/commit em branch de outra frente (`feat/logs-centralizados` no nervature); sem imprimir segredos; sem imprimir chaves privadas.

## Aceite

- Cada task GPG-1..7: teste próprio verde com contadores medidos, `bash -n`/`git diff --check` limpos, reviewer separado PASS, commit local por caminhos explícitos na branch da worktree e status atualizado em `TODO.md` na mesma ação.
- GPG-7: saída real com `CHECKS=N FAILS=0` provando instalação assinada nos 4 formatos em containers limpos e recusa de unsigned/adulterado/chave errada.
- GPG-8: suíte completa verde, reviewer final PASS por critério do desenho, specs/TODO atualizados, relatório curto ao operador com fingerprints públicos, placares e pendências de deploy (que só ocorrem com ok explícito).
