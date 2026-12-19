# GPG/RSA Package Signing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Assinar os quatro repositórios de pacotes do `nervature` (APT, RPM, APK e pacman) com chaves dedicadas, publicar as chaves públicas e fazer build/publish/prune/smoke falharem fechado sem assinatura válida.

**Architecture:** O `nfpm` assina `.deb`, `.rpm` e `.apk` internamente; uma biblioteca única em `media-stack/executor/scripts/lib/pipeline-package-signing.sh` materializa segredos de env, assina/verifica metadados de repositório e assinaturas destacadas do pacman, e é chamada por build, publish e prune. Public keys versionadas vão para `keys/` no `gh-pages`; o smoke instala pelos repositórios assinados reais em containers limpos.

**Tech Stack:** Bash, nfpm 2.43.0, GnuPG 2.4, OpenSSL 3, dpkg-scanpackages/createrepo_c/apk/repo-add, Docker containers, jq, python3.

**Spec:** `/home/ravi/projects/media-stack/docs/superpowers/specs/2026-12-18-gpg-package-signing-design.md` (commit local `a3457a8`).

## Global Constraints

- Segredos só em env/arquivo 0600; nunca em repo, git, imagem, artefato, argv, URL, stdout ou stderr.
- Chave GPG: RSA-4096 sign-only, UID `nervature release signing <pauloravileal@outlook.com>`, sem expiração, passphrase própria; chave APK: RSA-4096 PEM PKCS#1 tradicional cifrado, passphrase separada.
- Nomes públicos versionados: `keys/nervature-<keyid>.asc` (16 hex do key ID longo) e `keys/nervature-apk-<16hex>.rsa.pub` (16 primeiros hex do SHA256 do SPKI DER); `nfpm.yaml` usa `key_name` literal (nfpm não expande env nesse campo).
- Variáveis de segredo: `PIPELINE_PACKAGE_GPG_KEY_B64`, `PIPELINE_PACKAGE_GPG_PASSPHRASE`, `PIPELINE_PACKAGE_APK_KEY_B64`, `PIPELINE_PACKAGE_APK_PASSPHRASE`.
- Layout APK: estável `apk/x86_64/`; prerelease `apk/prerelease/<versão>/x86_64/`. Índice e pacotes no mesmo diretório.
- Nunca usar `repo-add --sign`, `trusted=yes`, `gpgcheck=0`, `--allow-untrusted` em smoke novo ou `SigLevel = Never`; nunca `git add -A`; commits com caminhos explícitos; sem push/merge/deploy sem ok do operador.
- Não tocar `/opt/stacks` nem `hub-executor:trace-95538a3`; rebuild do `hub-executor:local` e carga no hub de produção só no fechamento com ok.
- Worktrees: `~/projects/.worktrees/media-stack-gpg` (branch `feat/package-signing`, base `develop` com `a3457a8`) e `~/projects/.worktrees/nervature-gpg` (branch `feat/package-signing-keys`, base `develop`). Um escritor por worktree.
- Antes de qualquer task de código, o executor lê `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro; cada task termina com teste rodado e commit explícito local.

## Review Focus

- Env de chave ausente/vazio/whitespace não pode gerar pacote/índice unsigned com rc=0 — deve falhar nomeado antes de artefato/push.
- Passphrase errada, chave inválida/base64 ruim ou `nfpm`/`gpg`/`repo-add` fail-open não podem deixar arquivo parcial nem pendurar em prompt interativo.
- Segredo não pode vazar em stdout/stderr/argv/JSON/URL nem sobrar em temporários após exit.
- Árvore legada do `gh-pages` (sem `SHA256SUMS`/`keys`, APK plano, `1.14.2` unsigned) e canal prerelease não podem corromper o subtree estável nem perder chaves antigas.
- Falha pós-push (smoke por URL) em publish ou prune deve fazer rollback `force-with-lease` ao commit anterior, removendo chaves/assinaturas/artefatos novos.

---

### Task 0: Cerimônia das chaves reais (gestor; sem subagente de código)

**Files:**
- Create (fora do repo, 0700): `~/.config/nervature-release-secrets/{gpg-private.asc,gpg-passphrase,apk-private.rsa,apk-passphrase,gpg-public.asc,gpg-public-name,apk-public.rsa.pub,apk-public-name,hub-env.fragment}`
- Produz IDs para as tasks 2/5: `GPG_KEYID`, `GPG_FPR`, `APK_ID`.

- [ ] **Step 1: Gerar chaves com passphrases aleatórias e permissões 600**

```sh
umask 077
S=$HOME/.config/nervature-release-secrets
mkdir -p "$S" && chmod 700 "$S"
openssl rand -hex 32 > "$S/gpg-passphrase"
openssl rand -hex 32 > "$S/apk-passphrase"
gpg --batch --passphrase-file "$S/gpg-passphrase" \
  --quick-generate-key 'nervature release signing <pauloravileal@outlook.com>' rsa4096 sign 0
FPR=$(gpg --batch --with-colons --list-secret-keys -- 'pauloravileal@outlook.com' | awk -F: '/^fpr:/{print $10; exit}')
gpg --batch --pinentry-mode loopback --passphrase-file "$S/gpg-passphrase" \
  --export-secret-keys --armor "$FPR" > "$S/gpg-private.asc"
gpg --batch --armor --export "$FPR" > "$S/gpg-public.asc"
openssl genrsa -traditional -aes256 -passout file:"$S/apk-passphrase" -out "$S/apk-private.rsa" 4096
openssl rsa -in "$S/apk-private.rsa" -passin file:"$S/apk-passphrase" -pubout -out "$S/apk-public.rsa.pub"
KEYID=$(printf '%s' "$FPR" | tr 'A-F' 'a-f' | cut -c25-40)
APKID=$(openssl pkey -pubin -in "$S/apk-public.rsa.pub" -outform DER | sha256sum | cut -c1-16)
printf '%s\n' "nervature-${KEYID}.asc" > "$S/gpg-public-name"
printf '%s\n' "nervature-apk-${APKID}.rsa.pub" > "$S/apk-public-name"
```

- [ ] **Step 2: Gerar fragmento de env sem imprimir valores**

Criar `hub-env.fragment` (0600) com as quatro linhas `VAR=valor`, usando base64 de linha única para as chaves e passphrases hex; nunca exibir o conteúdo no chat/log. Prova: `LS=$(stat -c %a ...)` de todos os arquivos = `600` e dir `700`; `gpg --show-keys --with-colons gpg-public.asc` mostra 1 chave RSA sign-only; `openssl pkey -pubin -in apk-public.rsa.pub -noout` rc=0; `git status` dos dois repos limpo.

---

### Task 1: Biblioteca de assinatura e testes unitários (media-stack)

**Files:**
- Create: `executor/scripts/lib/pipeline-package-signing.sh`
- Create: `executor/tests/pipeline-package-signing.test.sh`
- Referência: `executor/scripts/lib/pipeline-package-lib.sh`, design doc.

**Interfaces:**
- Consome envs `PIPELINE_PACKAGE_{GPG_KEY_B64,GPG_PASSPHRASE,APK_KEY_B64,APK_PASSPHRASE}`; overrides `PIPELINE_GPG`, `PIPELINE_OPENSSL`, `PIPELINE_AR`, `PIPELINE_TAR`, `PIPELINE_GZIP`, `PIPELINE_PYTHON3`.
- Produz funções e exports (nomes exatos usados nas tasks 2–4):
  - `pkg_sign_init <workdir>` → 0/64/1; cria arquivos 600 em `<workdir>`, `gnupg/` 700, exporta `PKG_SIGN_WORKDIR`, `PKG_SIGN_GPG_FPR`, `PKG_SIGN_GPG_KEYID`, `PKG_SIGN_APK_ID`, `PKG_SIGN_GPG_KEY_FILE`, `PKG_SIGN_APK_KEY_FILE`, `PKG_SIGN_GPG_PUBLIC_FILE`, `PKG_SIGN_APK_PUBLIC_FILE`, `PKG_SIGN_PUBLIC_DIR`, `PKG_SIGN_GPG_PUBLIC_REL`, `PKG_SIGN_APK_PUBLIC_REL`, `PKG_SIGN_APK_KEY_NAME`.
  - `pkg_sign_cleanup`
  - `pkg_sign_export_nfpm_env` (exporta `NFPM_SIGN_KEY_FILE`, `NFPM_APK_KEY_FILE`, `NFPM_PASSPHRASE`, `NFPM_APK_PASSPHRASE`)
  - `pkg_sign_verify_deb <deb_file>`
  - `pkg_sign_pacman_package <pkg_file>` (cria `<pkg_file>.sig`)
  - `pkg_sign_verify_detached <payload> <sig_file>`
  - `pkg_sign_apt_release <release_file>` (cria `InRelease`, `Release.gpg`)
  - `pkg_sign_rpm_repomd <repomd_xml>` (cria `<repomd_xml>.asc`)
  - `pkg_sign_apk_index <apkindex_gz>` (assina in-place com RSA/SHA1 e `.SIGN.RSA.<PKG_SIGN_APK_KEY_NAME>`)
  - `pkg_sign_pacman_repo_db <repo_dir>` (assina `nervature.db.tar.gz`/`nervature.files.tar.gz`, cria cópias regulares `.db`/`.files` e `.db.sig`/`.files.sig`, sem symlinks)
  - `pkg_sign_publish_keys <tree>` (escreve públicas ativas em `keys/`, preserva outras)
  - `pkg_sign_verify_tree <tree> <version> <channel>` (verifica APT/RPM/pacman/APK assinados)

- [ ] **Step 1: escrever o teste primeiro (RED)**

Em `pipeline-package-signing.test.sh` (harness `ok`/`fail`/`CHECKS`/`FAILS` como os outros testes), gerar chaves efêmeras GPG RSA (tamanho pequeno de teste) + RSA APK em tempdir 700, exportar as 4 envs, e cobrir:
  - env ausente → `pkg_sign_init` retorna `64` e não deixa arquivo no workdir;
  - base64 inválida/chave errada/passphrase errada → retorno `1` nomeado, sem hang e sem vazar valor em stdout/stderr/argv (fake/log de argv);
  - init OK → permissões 600 nos arquivos de segredo, nomes `PKG_SIGN_GPG_PUBLIC_REL`/`PKG_SIGN_APK_PUBLIC_REL` com `keys/nervature-<16hex>.asc` e `keys/nervature-apk-<16hex>.rsa.pub`, `PKG_SIGN_APK_KEY_NAME == basename do APK rel`;
  - `pkg_sign_apt_release`/`pkg_sign_rpm_repomd`/`pkg_sign_pacman_package`/`pkg_sign_pacman_repo_db` assinam e verificam com gpg real; alterar 1 byte do arquivo/assinatura → verificação falha;
  - `pkg_sign_apk_index` assina índice real (`apk index` ou fixture tar.gz) e `pkg_sign_verify_tree` aceita; assinatura/chave adulterada falha;
  - `pkg_sign_verify_deb` aceita deb com membro `_gpgorigin` e rejeita sem;
  - `pkg_sign_publish_keys` escreve públicas, preserva chave antiga em `keys/` (append-only), e cleanup remove temporários.

- [ ] **Step 2: rodar e ver falhar**

Run: `bash executor/tests/pipeline-package-signing.test.sh`
Expected: FAIL por `pipeline-package-signing.sh` inexistente.

- [ ] **Step 3: implementar a biblioteca**

Implementar cada função com `return 1`/named log em erro, passphrase só por pipe/file, `GNUPGHOME` com `--homedir "$PKG_SIGN_WORKDIR/gnupg"`, `gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 ...`, openssl `-passin file:` 600, gzip member splitting via python3 (`zlib.decompressobj(31)` + `tarfile`) para verificar índice APK. `pkg_sign_init` retorna 64 para env ausente/whitespace. `pkg_sign_export_nfpm_env` não imprime nada.

- [ ] **Step 4: rodar até verde e `bash -n`**

Run: `bash -n executor/scripts/lib/pipeline-package-signing.sh && bash executor/tests/pipeline-package-signing.test.sh`
Expected: `X/X checks passed`, 0 FAIL.

- [ ] **Step 5: revisão separada e commit local**

Reviewer read-only verifica itens do spec e vazamento; corrigir; `git add executor/scripts/lib/pipeline-package-signing.sh executor/tests/pipeline-package-signing.test.sh && git commit -m "feat(packages): add signing library for package repositories" -- executor/scripts/lib/pipeline-package-signing.sh executor/tests/pipeline-package-signing.test.sh`.

---

### Task 2: Build assina pacotes e smoke local verifica (media-stack)

**Files:**
- Modify: `executor/scripts/pipeline-package-build.sh`
- Modify: `executor/scripts/lib/pipeline-package-lib.sh` (apenas `pkg_smoke_install_one` e `pkg_artifact_relpath`/`pkg_apk_base` se necessário nesta task)
- Modify: `executor/tests/pipeline-package-build.test.sh`

**Interfaces:**
- Consome `pkg_sign_init`, `pkg_sign_export_nfpm_env`, `pkg_sign_verify_deb`, `pkg_sign_pacman_package`, `pkg_sign_verify_detached`, `pkg_sign_cleanup` da Task 1.
- `packages.json` e JSON de saída: artefato pacman ganha `signature: {name: "<arquivo>.sig", sha256: "<hex>"}`.
- `pkg_smoke_install_one <dir> <format> <file> <version> <keys_dir>`: 5º argumento obrigatório com públicas (`nervature-*.asc`, `nervature-apk-*.rsa.pub`).

- [ ] **Step 1: atualizar o teste primeiro (RED)**

Em `pipeline-package-build.test.sh`: adicionar fakes/overrides de `pipeline-package-signing.sh` e casos:
  - falta de cada uma das 4 envs → exit 64 antes de `cargo`/`nfpm`, stdout vazio;
  - fake `nfpm` gera pacote sem assinatura → build falha nomeado antes do JSON;
  - sucesso stable e prerelease → `.sig` do pacman existe, `signature.name/sha256` no JSON e `packages.json`; `pkg_smoke_install_one` chamado com `keys_dir`; `NFPM_PASSPHRASE`/`NFPM_APK_PASSPHRASE`/`NFPM_SIGN_KEY_FILE`/`NFPM_APK_KEY_FILE` chegaram só no env do `nfpm` (não em argv/log); stdout só JSON; diretório secreto temporário removido; passphrase/base64 não aparecem em stdout/stderr.
  - runs existentes de preview/estável/prerelease atualizados para o novo argumento de smoke/assinatura.

- [ ] **Step 2: rodar e ver falhar**

Run: `bash executor/tests/pipeline-package-build.test.sh`
Expected: FAIL pelos casos novos.

- [ ] **Step 3: implementar build**

No `pipeline-package-build.sh`: criar `WORK_SECRETS=$(mktemp -d ...)` com `chmod 700`, chamar `pkg_sign_init || exit $?` cedo (após validar inputs), incluir `$WORK_SECRETS` no cleanup; `pkg_sign_export_nfpm_env` no subshell do nfpm; canonicalizar o `.apk` do nfpm via `pkg_apk_canonical_name` (lê `.PKGINFO`; renomeia dentro de `$NFPM_OUT` para `<pkgname>-<pkgver>.apk` antes de smoke/SHA/JSON, falhando nomeado sem `.PKGINFO` válido); chamar `pkg_sign_verify_deb` para o `.deb`; `pkg_sign_pacman_package` para o `.pkg.tar.zst`; antes do smoke copiar públicas para `PKG_SIGN_PUBLIC_DIR` (ou usar dir da lib) e chamar `pkg_smoke_install_one` com ele; adicionar `signature` do pacman nos JSONs; `pkg_sign_cleanup` no cleanup. Atualizar `pkg_smoke_install_one`:
  - deb: manter instalação + verificação de assinatura embutida no caller/`ar` (se não no caller, incluir no script do container? Manter no executor via `pkg_sign_verify_deb`);
  - rpm (fedora): montar `$keys_dir:/keys:ro`, `rpm --import /keys/nervature-*.asc`, `rpm --checksig "/pkg/$1"` exigindo `digests signatures OK`, instalar;
  - apk (alpine): montar `$keys_dir:/keys:ro`, `apk verify --keys-dir /keys "/pkg/$1"` exigindo OK/ausência de UNTRUSTED, copiar pública para `/etc/apk/keys/` e `apk add --no-cache "/pkg/$1"` sem `--allow-untrusted`;
  - pacman (arch): montar `$keys_dir:/keys:ro` e o diretório do pacote com `.sig`, importar pública em GNUPGHOME temp, `gpg --verify "/pkg/$1.sig" "/pkg/$1"`, instalar com `pacman -U --noconfirm "/pkg/$1"`.

- [ ] **Step 4: rodar até verde**

Run: `bash -n executor/scripts/pipeline-package-build.sh executor/scripts/lib/pipeline-package-lib.sh && bash executor/tests/pipeline-package-build.test.sh && bash executor/tests/pipeline-package-publish.test.sh`
Expected: build verde; publish antigo pode falhar até Task 3 (declarar); `bash -n` OK.

- [ ] **Step 5: revisão separada e commit local**

`git add executor/scripts/pipeline-package-build.sh executor/scripts/lib/pipeline-package-lib.sh executor/tests/pipeline-package-build.test.sh && git commit -m "feat(packages): sign distro packages during build and verify local smoke" -- ...`.

---

### Task 3: Publish assina índices/chaves, layout APK e smoke assinado (media-stack)

**Files:**
- Modify: `executor/scripts/pipeline-package-publish.sh`
- Modify: `executor/scripts/lib/pipeline-package-lib.sh`
- Modify: `executor/tests/pipeline-package-publish.test.sh`

**Interfaces:**
- Usa `pkg_sign_*` da Task 1 e `pkg_smoke_install_one <dir> <fmt> <file> <version> <keys_dir>` da Task 2.
- `pkg_artifact_relpath` APK: `apk/x86_64/<name>` stable / `apk/prerelease/<version>/x86_64/<name>` prerelease; `pkg_apk_base` idem.
- `pkg_required_index_paths <version> <channel>` passa a listar `InRelease`, `Release.gpg`, `repomd.xml.asc`, `APKINDEX.tar.gz` em `x86_64`, `.db`/`.db.sig`/`.files`/`.files.sig` e `.db.tar.gz`/`.db.tar.gz.sig`/`.files.tar.gz`/`.files.tar.gz.sig` (e paths prerelease equivalentes; aliases são cópias regulares, nunca symlink).
- `pkg_primary_index_paths` atualiza APK para `<base>/x86_64/APKINDEX.tar.gz`.
- `pkg_manifest_files` inclui todo arquivo regular em `apt/ rpm/ apk/ pacman/ keys/` + `index.html`.
- `pkg_validate_tree` exige as chaves públicas (`keys/nervature-*.asc`, `keys/nervature-apk-*.rsa.pub`), os índices assinados e `SHA256SUMS`; `pkg_write_index_html <tree> <gpg_pub_rel> <gpg_fpr> <apk_pub_rel>` gera instruções assinadas; novo `pkg_smoke_signed_repo <format> <version> <channel> <url_base> <keys_dir>` instala pelo repositório publicado em container limpo.

- [ ] **Step 1: atualizar teste primeiro (RED)**

Em `pipeline-package-publish.test.sh`, usar chaves efêmeras reais e fakes/overrides para `gpg`/`openssl`/`docker`/`curl`; cobrir:
  - manifest pacman sem `signature` ou `.sig` com sha errado → exit 1 nomeado antes do clone/push;
  - sucesso stable: fase 1 copia artefatos + `.sig` pacman + `keys/` e regenera `SHA256SUMS` sem mudar índices estáveis antigos; fase 2 promove índices assinados, `index.html` assinado, `keys/`; `smoke_signed_repo` recebe URL/chaves corretas; `index.html` sem `trusted=yes`/`gpgcheck=0`/`--allow-untrusted`/`SigLevel = Never` e contém `signed-by=`, `gpgcheck=1`, `repo_gpgcheck=1`, chave APK;
  - sucesso prerelease: árvore stable (índices/artefatos/chaves antigos) byte-idêntica, só paths `*/prerelease/<version>/...` e eventual key nova;
  - falha de assinatura antes do push: nada empurrado, exit 1;
  - falha do smoke pós-push da fase 1: rollback restaura `OLD_COMMIT` incluindo remoção de keys/artefatos/sigs; falha na fase 2/pós-promoção: rollback restaura `OLD_COMMIT` removendo as duas fases;
  - migração: seed com `1.14.2` unsigned e APK plano, sem `SHA256SUMS`/`keys`; stable promove e remove flat APK; prerelease não remove flat APK estável;
  - segredo não vaza em argv/stdout/stderr/JSON; temporários removidos;
  - `pipeline-package-publish.test.sh` antigo continua verde (58/58 base).

- [ ] **Step 2: rodar e ver falhar**

Run: `bash executor/tests/pipeline-package-publish.test.sh`
Expected: FAIL nos novos casos.

- [ ] **Step 3: implementar lib + publish**

- `pipeline-package-lib.sh`: atualizar paths/manifest/validate/HTML/smoke; adicionar `pkg_smoke_signed_repo` com scripts de container: APT `signed-by=/etc/apt/keyrings/nervature.asc` (chave montada de `keys_dir`), RPM `gpgcheck=1`+`repo_gpgcheck=1`+`gpgkey=file:///keys/<gpg-rel>`, APK chave em `/etc/apk/keys/<apk-rel>`, pacman `SigLevel = Required DatabaseOptional` + chave importada/locally signed; instalando `nervature` da URL do canal (stable base ou prerelease base) e conferindo `nrv --version`.
- `pipeline-package-publish.sh`: init/cleanup de segredos no início; validar `signature` pacman; copiar `.sig` pacman para `$STAGE/${ART_REL[pacman]}.sig`; gerar índices; em stable remover flat APK legado de `$STAGE`; assinar `Release` (APT), `repomd.xml` (RPM), `APKINDEX.tar.gz` (APK) e db/files (pacman); `pkg_sign_publish_keys "$STAGE"`; `pkg_write_index_html "$STAGE" "$PKG_SIGN_GPG_PUBLIC_REL" "$PKG_SIGN_GPG_FPR" "$PKG_SIGN_APK_PUBLIC_REL"`; `pkg_validate_tree` + `pkg_sign_verify_tree`; gerar/verificar `SHA256SUMS`; `stage_paths` inclui `keys`; fase 1 copia artefatos + `.sig` pacman + `keys/` e não índices; smoke artefatos local com `keys_dir="$STAGE/keys"` + fetch_verify keys/SHA; fase 2 sync + `smoke_metadata` + `pkg_smoke_signed_repo` dos 4 formatos; prerelease commit único + `smoke_metadata` + `pkg_smoke_signed_repo`; rollback `force-with-lease` em qualquer falha pós-push. `METADATA_RELS` inclui os arquivos de `pkg_required_index_paths` e `$PKG_SIGN_GPG_PUBLIC_REL`/`$PKG_SIGN_APK_PUBLIC_REL`.

- [ ] **Step 4: rodar até verde**

Run: `bash -n executor/scripts/lib/pipeline-package-lib.sh executor/scripts/pipeline-package-publish.sh && bash executor/tests/pipeline-package-publish.test.sh`
Expected: todos os checks verdes.

- [ ] **Step 5: revisão separada e commit local**

`git add ... && git commit -m "feat(packages): sign repository metadata, publish keys and smoke signed repos" -- ...`.

---

### Task 4: Prune preserva chaves, remove `.sig` órfão, re-assina e faz smoke pós-push (media-stack)

**Files:**
- Modify: `executor/scripts/pipeline-package-prune.sh`
- Modify: `executor/tests/pipeline-package-prune.test.sh`

**Interfaces:**
- Usa `pkg_sign_*` da Task 1 e `pkg_smoke_signed_repo` da Task 3.
- Novas envs consumidas: `PIPELINE_PACKAGE_URL_BASE` (default `https://raw.githubusercontent.com/ravileal/nervature/gh-pages`), `PIPELINE_PACKAGE_CURL` (default curl).

- [ ] **Step 1: atualizar teste primeiro (RED)**

Em `pipeline-package-prune.test.sh`, cobrir:
  - descoberta APK em `apk/x86_64/nervature-*.apk` (nome canônico `nervature-<pkgver>.apk`, incluindo `_` de prerelease do nfpm); seed antigo plano + `1.14.2`; flat APK legado é removido/registrado e só versão mantida permanece nos 4 formatos;
  - `.sig` pacman da versão removida some junto (`removed` registra path); `.sig` da versão mantida permanece;
  - `keys/` existentes são preservadas byte-idênticas; se ausentes, públicas ativas são publicadas;
  - índices regenerados são re-assinados (APT/RPM/APK/pacman); `pkg_validate_tree` + `pkg_sign_verify_tree` + `SHA256SUMS` verdes; falha de assinatura antes do push → exit 1 sem push;
  - smoke pós-push por URL dos 4 formatos (`pkg_smoke_signed_repo`) roda para o canal mantido; se falhar → rollback `force-with-lease` ao `OLD_COMMIT` verificado por `ls-remote`, exit 1;
  - entradas atuais de referência/`keep previous`/sem fonte continuam verdes; segredos sem vazamento; temporários removidos.

- [ ] **Step 2: rodar e ver falhar**

Run: `bash executor/tests/pipeline-package-prune.test.sh`
Expected: FAIL nos novos casos.

- [ ] **Step 3: implementar prune**

Init/cleanup de segredos; atualizar `stable_versions_in_tree`/`remove_old_stable_files`/`remove_old_prerelease_dirs` para novo layout APK + `.sig` pacman; remover flat APK legado do stable (com `record_removed`); preservar `keys/` (não apagar; publicar ativas se faltarem); re-gerar indices e chamar assinatura de cada metadado + `pkg_sign_verify_tree`; `stage_paths` inclui `keys`; após push, buscar públicas via `PIPELINE_PACKAGE_CURL` de `URL_BASE/keys/...`, comparar SHA256 com o tree e rodar `pkg_smoke_signed_repo` para deb/rpm/apk/pacman; em falha rollback `force-with-lease` para `OLD_COMMIT` e exit 1. Atualizar cabeçalho de env do script.

- [ ] **Step 4: rodar até verde**

Run: `bash -n executor/scripts/pipeline-package-prune.sh && bash executor/tests/pipeline-package-prune.test.sh`
Expected: todos os checks verdes.

- [ ] **Step 5: revisão separada e commit local**

`git add ... && git commit -m "feat(packages): keep signing keys and re-sign pruned repositories" -- ...`.

---

### Task 5: Config do hub, Dockerfile e docs do media-stack (media-stack)

**Files:**
- Modify: `executor/Dockerfile`
- Modify: `scripts/events.json`
- Modify: `docker-compose.hub.yml`
- Modify: `setup.sh`
- Modify: `executor/README.md`, `README.md`
- Modify: `executor/tests/executor-image.test.sh`
- Modify: `scripts/tests/pipeline-config-pins.test.sh`
- Modify: `scripts/tests/compose-hub-env.test.sh`
- Modify: `scripts/tests/setup-deps-flow.test.sh`

**Interfaces:**
- Envs novos em `events.json` (build/publish/prune de `nervature-packages-release`), `docker-compose.hub.yml`, `setup.sh` (preservar do `.env` anterior, gravar no `.env` novo, mascarar no dump): os 4 nomes globais.

- [ ] **Step 1: testes primeiro (RED)**

Adicionar asserções:
  - `pipeline-config-pins.test.sh`: cada estágio build/publish/prune declara os 4 nomes em `env`; nenhum estágio checkout/gates os declara; `provision.yaml`/`nerv.json` não recebem;
  - `compose-hub-env.test.sh`: `docker compose config` com `.env.example` + vars mostra os 4 nomes em `environment` do serviço hub (e não em `--executor-env` global);
  - `setup-deps-flow.test.sh`: execução fake com as 4 vars existentes preserva/grava no `.env` e o dump não contém os valores (mostra `<oculto>`); reexecução sem elas preserva do `.env` anterior;
  - `executor-image.test.sh`: inventário inclui `libarchive-tools` (ou `bsdtar`), `binutils`/`ar`, `gnupg`, `openssl`.
Rodar os testes e ver falhar.

- [ ] **Step 2: implementar config/Dockerfile/setup/docs**

- `Dockerfile`: adicionar `libarchive-tools`, `binutils`, `gnupg`, `openssl` ao apt install (mesma camada).
- `events.json`: adicionar 4 nomes no `env` de build/publish/prune de `nervature-packages-release`.
- `docker-compose.hub.yml`: repassar `${PIPELINE_PACKAGE_*:-}` no `environment` do hub, perto de `GITHUB_TOKEN`/`GHCR_TOKEN`.
- `setup.sh`: defaults vazios, preservação padrão `if [ -z ... ] && -f .env`, linhas no heredoc `.env`, `export`, máscaras `-e 's/^VAR=.*/VAR=<oculto>/'`.
- `executor/README.md`/`README.md`: documentar envs de assinatura, fluxo assinado, `keys/`, layout APK `x86_64`, rotação e rebuild do executor.

- [ ] **Step 3: rodar testes verdes**

Run:
```
bash executor/tests/executor-image.test.sh
bash scripts/tests/pipeline-config-pins.test.sh
bash scripts/tests/compose-hub-env.test.sh
bash scripts/tests/setup-deps-flow.test.sh
python3 -m unittest scripts/tests/test_events_render.py
```
Expected: todos verdes, 0 FAIL.

- [ ] **Step 4: revisão separada e commit local**

`git add ... && git commit -m "chore(packages): wire signing secrets and executor tooling" -- ...`.

---

### Task 6: Nervature nfpm config, chaves públicas e docs assinados (nervature — worktree próprio)

**Files (worktree `~/projects/.worktrees/nervature-gpg`):**
- Modify: `packaging/nfpm.yaml`
- Create: `packaging/keys/nervature-<keyid>.asc`
- Create: `packaging/keys/nervature-apk-<16hex>.rsa.pub`
- Modify: `packaging/README.md`, `README.md`
- Modify: `TODO.md`

**Interfaces:**
- Usa arquivos públicos reais da Task 0 (`gpg-public.asc`, `apk-public.rsa.pub`, `gpg-public-name`, `apk-public-name`).
- `key_name` literal no `nfpm.yaml` deve ser exatamente o basename de `apk-public.rsa.pub`.

- [ ] **Step 1: teste/validação primeiro (RED)**

Verificar via comando que antes falha: `grep -q 'signature:' packaging/nfpm.yaml` (deve falhar hoje) e que docs ainda contêm `unsigned`/`trusted=yes`/`gpgcheck=0`/`--allow-untrusted`/`SigLevel = Never`.

- [ ] **Step 2: atualizar nfpm.yaml e adicionar chaves públicas reais**

Adicionar:
```yaml
deb:
  signature:
    key_file: ${NFPM_SIGN_KEY_FILE}
    type: origin
    method: debsign
rpm:
  signature:
    key_file: ${NFPM_SIGN_KEY_FILE}
apk:
  signature:
    key_file: ${NFPM_APK_KEY_FILE}
    key_name: <basename literal da chave APK gerada>
```
Copiar as públicas para `packaging/keys/` com os nomes reais; não copiar nada privado.

- [ ] **Step 3: atualizar docs e runbook**

Em `packaging/README.md` e `README.md`: comandos assinados APT (`signed-by`), RPM (`gpgcheck=1`, `repo_gpgcheck=1`, `gpgkey=https://ravileal.github.io/nervature/keys/<nome>`), APK (`/etc/apk/keys/<nome-apk>`, sem `--allow-untrusted`, URL `/apk`), pacman (`pacman-key --add` + `--lsign-key <fingerprint>` + `SigLevel = Required DatabaseOptional`), URLs dos 4 repos, fingerprint GPG + SHA256/16hex da chave APK, procedimento de rotação (chave nova ao lado, atualizar `key_name` literal e docs, retirar antiga só sem artefatos). Remover textos que dizem unsigned/`trusted=yes`/`gpgcheck=0`/`--allow-untrusted`/`SigLevel = Never`; atualizar seção de validação/histórico sem contradizer.

- [ ] **Step 4: validar**

Run:
```
grep -q 'signature:' packaging/nfpm.yaml
gpg --batch --with-colons --import-options show-only --import packaging/keys/nervature-<keyid>.asc
openssl pkey -pubin -in packaging/keys/nervature-apk-<16hex>.rsa.pub -noout
! grep -RniE 'trusted=yes|gpgcheck=0|--allow-untrusted|SigLevel = Never|currently unsigned' packaging/README.md README.md
git diff --check
```
Expected: rc=0 em tudo; 1 chave pública em cada arquivo; docs sem termos unsigned.

- [ ] **Step 5: revisão separada e commit local**

Reviewer separado confere nfpm YAML/key_name/docs/fingerprints; `git add packaging/nfpm.yaml packaging/keys packaging/README.md README.md TODO.md && git commit -m "feat(packaging): sign distro packages and publish release keys" -- ...`.

---

### Task 7: Prova real de assinatura com ferramentas e containers (media-stack)

**Files:**
- Create: `executor/tests/pipeline-package-signing-real.test.sh` (executável manual/opt-in; usa Docker real)
- Modify: `TODO.md` (status)

**Interfaces:**
- Usa a biblioteca da Task 1, scripts de índice da `pipeline-package-lib.sh`, `pkg_smoke_signed_repo` da Task 3 e `packaging/nfpm.yaml` da Task 6? Para não depender de cargo build, usa config nfpm fixture temporária equivalente (`deb/rpm/apk` com pacote fixture `nervature`/binário stub) e chaves efêmeras; exercita as mesmas funções de assinatura/smoke.

- [ ] **Step 1: escrever o roteiro real**

Script gera chaves efêmeras (GPG RSA 2048 e RSA APK 2048), exporta envs, cria pacotes reais via `nfpm` com assinatura (`deb`, `rpm`, `apk`), deriva o nome canônico do APK com `pkg_apk_canonical_name` (sem renomear manualmente para outro nome fixo), gera `.sig` pacman, monta árvore `apt/rpm/apk/pacman/keys` chamando as funções de índice e assinatura, sobe HTTP server local em porta livre, roda containers limpos `debian:trixie-slim`, `fedora:41`, `alpine:3.20`, `archlinux` com `pkg_smoke_signed_repo`; depois testa negativos: índice unsigned, assinatura adulterada, pacote trocado, chave ausente e nome cru do nfpm não servido (canônico obrigatório) → instalação recusada. Limpa containers/temp/porta e imprime placar `CHECKS`/`FAILS`.

- [ ] **Step 2: executar em imagem executora com ferramentas**

Construir imagem temporária `hub-executor:verify-gpg` a partir do `executor/Dockerfile` atualizado (nunca tocar `hub-executor:local`/`trace-95538a3`), rodar o teste montando socket Docker e scripts; remover a imagem/containers temporários ao fim. Para `nfpm` real, usar a imagem executora; para `repo-add`, confirmar `bsdtar` presente.
Expected: `CHECKS=N FAILS=0` com positivos de instalação assinada nos 4 formatos e todos os negativos recusando.

- [ ] **Step 3: registrar provas e revisão**

Guardar saída resumida (sem chaves) no relatório/TODO; reviewer separado lê script e saída; corrigir falhas e repetir até verde. Commit:
`git add executor/tests/pipeline-package-signing-real.test.sh TODO.md && git commit -m "test(packages): prove signed repositories install in clean containers" -- ...`.

---

### Task 8: Fechamento, suíte completa, specs e gate do operador

**Files:**
- Modify: `TODO.md` (media-stack e nervature; status done/blocked)
- Modify: `~/projects/specs/media-stack/pipeline-publish-contract.md`, `pipeline-rollout-plan.md`, `pipeline-inventory.md`, `~/projects/specs/TODO.md` (atualizar contrato de assinatura e registro; commit local, push só com ok)
- Update: `docs/superpowers/plans/2026-12-18-gpg-package-signing.md` checkboxes? (opcional; TODO.md é o placar)

- [ ] **Step 1: rodar suíte completa do escopo e regressões**

```
bash executor/tests/pipeline-package-signing.test.sh
bash executor/tests/pipeline-package-build.test.sh
bash executor/tests/pipeline-package-publish.test.sh
bash executor/tests/pipeline-package-prune.test.sh
bash executor/tests/executor-image.test.sh
bash executor/tests/pipeline-build.test.sh
bash executor/tests/pipeline-publish-image.test.sh
bash executor/tests/pipeline-smoke-image.test.sh
bash executor/tests/pipeline-promote-image.test.sh
bash executor/tests/pipeline-prune-images.test.sh
bash scripts/tests/pipeline-config-pins.test.sh
bash scripts/tests/compose-hub-env.test.sh
bash scripts/tests/setup-deps-flow.test.sh
python3 -m unittest scripts/tests/test_events_render.py
git diff --check
```
Expected: todos verdes; registrar contadores medidos.

- [ ] **Step 2: revisão final separada**

Reviewer read-only recebe design + diff completo das duas branches/worktrees e devolve PASS/FAIL por critério do spec, checando segredos ausentes (`git grep` por padrões de key/passphrase e por `trusted=yes`/`gpgcheck=0`/`--allow-untrusted`/`SigLevel = Never` em docs/smoke novo), layout APK, rollback, testes negativos e escopo. Corrigir até PASS.

- [ ] **Step 3: atualizar `TODO.md` e specs e commitar localmente**

Marcar tasks done com prova (números/testes), registrar fingerprints públicos e decisão de deploy; atualizar `pipeline-publish-contract.md` (substituir "unsigned; decisão separada" pelo contrato assinado) e rollout plan/inventory; commit local por caminhos explícitos em cada repo. Sem push/merge/deploy.

- [ ] **Step 4: relatório ao operador e gate de deploy**

Reportar em português curto: placares, chaves/fingerprints públicos, caminhos das privadas (sem valores), toda a mudança e o que falta para produção: `git push`/merge das branches (com ok), rebuild do `hub-executor:local`/deploy do hub via pipeline, carregar `hub-env.fragment` no `.env` do stack de produção (edição de `/opt/stacks/anime2` só com ok explícito), e execução real da pipeline `nervature-packages-release` com release assinada. Não executar nenhum desses passos sem o ok.
