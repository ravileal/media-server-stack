# Desenho — Assinatura GPG/RSA dos pacotes e índices do nervature

Status: aprovado — implementação local concluída (2026-12-19); push/merge/deploy aguardando ok explícito do operador
Escopo: pipeline `nervature-packages-release` no `media-stack`, config de empacotamento no `nervature`, docs/index e chaves do operador. Fora de escopo: imagens OCI (seguem por digest), GitHub Actions, rotina automática e deploy de produção sem ok.

## Intenção

Os quatro repositórios de pacotes publicados no `gh-pages` do `nervature`
(APT, RPM, APK e pacman) hoje são unsigned: o cliente precisa desligar a
verificação (`trusted=yes`, `gpgcheck=0`, `--allow-untrusted`,
`SigLevel = Never`) e o HTTPS/SHA256 não protege contra comprometimento do
repo ou de um mirror. O operador decidiu assinar os quatro formatos com
chaves novas dedicadas, para que a instalação normal verifique a origem do
pacote e dos índices.

## Abordagens consideradas

1. **Escolhida — assinatura embutida no nfpm + assinatura explícita de
   índices no script.** O `nfpm 2.43.0` assina `.deb`, `.rpm` e `.apk`
   internamente (PGP para deb/rpm; RSA próprio do Alpine para apk), sem
   `rpm`/`rpmsign`/`debsign` externos. Os metadados de repositório
   (`Release` do APT, `repomd.xml` do RPM, `APKINDEX` do APK e db/files do
   pacman) são assinados por uma biblioteca única da pipeline com `gpg` e
   `openssl` já presentes no executor (mais `bsdtar` para o `repo-add`).
   Vantagem: menos ferramentas, uma política só, assinatura de pacote e de
   índice. Custo: o nfpm falha em silêncio se a chave não for passada, e o
   `repo-add --sign` também dá rc=0 sem criar `.sig`; a pipeline precisa
   exigir chaves e verificar cada assinatura explicitamente.
2. **Ferramentas externas (`debsign`, `dpkg-sig`, `rpmsign`, `repo-add
   --sign`).** Mais pacotes/imagens e passphrase via gpg-agent nos scripts;
   o `.deb` do nfpm continua precisando de config própria, e o `repo-add
   --sign` continua fail-open. Sem ganho de segurança.
3. **Só assinar metadados, sem assinatura por pacote.** Menos arquivos, mas
   `dnf` e `pacman` ainda exigiriam relaxar a checagem de pacote
   (`gpgcheck=0` / `SigLevel = PackageNever`), deixando um buraco no
   contrato. Rejeitada.

## Chaves e segredos

- **GPG (APT, RPM, pacman):** chave RSA-4096 dedicada, primária
  sign-only, sem subchave, UID `nervature release signing
  <pauloravileal@outlook.com>`, sem expiração (rotação documentada; rotina
  automática está fora desta frente). Passphrase aleatória própria.
- **RSA do APK (Alpine não aceita GPG):** chave RSA-4096 em PEM PKCS#1
  tradicional cifrado (`BEGIN RSA PRIVATE KEY` + `Proc-Type:
  4,ENCRYPTED`), porque o nfpm 2.43 recusa PKCS#8 cifrado. Passphrase
  aleatória separada. O nome público é `nervature-apk-<16hex>.rsa.pub`
  (ver abaixo), que casa com a entrada
  `.SIGN.RSA.nervature-apk-<16hex>.rsa.pub` do pacote e do índice.
- **Custódia:** as chaves privadas e passphrases ficam só em arquivos
  locais do operador (`~/.config/nervature-release-secrets/`, diretório
  0700, arquivos 0600) e, no deploy, em variáveis do ambiente do hub (`.env`
  do stack, 0600). Nunca em repo, git, imagem, artefato, argv, URL, stdout
  ou stderr. As públicas vão para `nervature/packaging/keys/` (versionadas)
  e para `gh-pages/keys/` (publicadas).
- **Transporte até o executor:** sem mount novo no hub. O ambiente do hub
  fornece quatro variáveis de nome fixo, repassadas apenas aos estágios
  build/publish/prune pelo `stage.env` do `events.json`:
  - `PIPELINE_PACKAGE_GPG_KEY_B64` — base64 de linha única da chave privada
    OpenPGP em ASCII armor;
  - `PIPELINE_PACKAGE_GPG_PASSPHRASE` — passphrase só com caracteres seguros
    para `.env`;
  - `PIPELINE_PACKAGE_APK_KEY_B64` — base64 da chave PEM privada do APK;
  - `PIPELINE_PACKAGE_APK_PASSPHRASE` — passphrase separada.
  A biblioteca de assinatura decodifica para arquivo temporário 0600 num
  diretório 0700, importa a chave GPG num `GNUPGHOME` temporário 0700 e
  apaga tudo em `trap EXIT`. Passphrase vai ao nfpm por
  `NFPM_PASSPHRASE`/`NFPM_APK_PASSPHRASE` (variável de ambiente da
  invocação), ao gpg por `--pinentry-mode loopback --passphrase-fd 0`
  (pipe) e ao openssl por `-passin file:` temporário 0600. Nenhum valor
  entra em argv.
- **Chave pública publicada (nomes versionados):** o publish/prune deriva a
  identidade da chave ativa e publica em `keys/`:
  - `keys/nervature-<keyid>.asc` — chave pública GPG em ASCII armor,
    `<keyid>` = 16 hex finais do fingerprint (key ID longo);
  - `keys/nervature-apk-<16hex>.rsa.pub` — chave pública RSA do APK,
    `<16hex>` = primeiros 16 hex do SHA256 do SPKI DER da pública.
  O `apk.signature.key_name` do `nfpm.yaml` precisa ser literal
  `nervature-apk-<16hex>.rsa.pub` (o nfpm 2.43 não expande env nesse
  campo; `key_file` expande). `keys/` é append-only: rotação publica a
  chave nova ao lado das antigas e só remove uma chave antiga quando
  nenhum metadado/pacote assinado por ela existir mais. Prune nunca apaga
  `keys/`. O `index.html` é gerado com os nomes ativos derivados das
  chaves; docs/READMEs registram fingerprint GPG e SHA256/16hex da chave
  APK para verificação fora-de-banda.
- **Rotação:** o código desta frente não assina com duas chaves ao mesmo
  tempo; ela fica pronta para sobreposição (nomes versionados, `keys/`
  append-only) e o procedimento documentado é: gerar chave nova, atualizar
  `nfpm.yaml` (nome literal da chave APK) e docs/fingerprint no release do
  `nervature`, publicar a pública nova via release estável, atualizar a
  configuração dos clientes para a chave nova e só então retirar a pública
  antiga quando não houver mais artefato/índice assinado por ela.

## Migração do tree atual e chaves de produção

- O `gh-pages` atual (HEAD `e12f7a2`, 2026-12-18) tem só a versão estável
  `1.14.2` unsigned, layout APK plano, sem `SHA256SUMS`, `keys/` nem
  prerelease. A `1.14.2` **não será re-assinada**: o primeiro release
  estável assinado promove os índices assinados da árvore (fase 2), remove
  os arquivos planos legados do APK nessa promoção e o estágio `prune`
  seguinte, após o verde e a prova de referência, remove a `1.14.2` e
  re-assina os índices só com as versões mantidas. Se o prune for
  bloqueado por referência em uso, a `1.14.2` permanece e o bloqueio é
  nomeado; clientes estritos de RPM/APK/pacman recusam o pacote antigo
  unsigned e instalam a versão nova assinada; o APT confia no hash da
  `Release` assinada.
- **Chaves de produção nesta frente:** depois da aprovação do desenho, o
  passo inicial gera as duas chaves reais dedicadas (GPG e RSA APK) em
  `~/.config/nervature-release-secrets/` (0700/0600), commita as públicas
  reais e fingerprints em `nervature/packaging/keys/` e docs, e valida a
  pipeline com essas chaves num hub/executor descartável. As privadas nunca
  vão para repo; a carga delas no `.env` do hub de produção, o rebuild do
  `hub-executor:local` e o deploy no hub só acontecem no fechamento com ok
  explícito do operador.
- **Rollback transacional do publish (preservado):** se o push da fase 1
  falhar, nada foi publicado; se o push da fase 1 andar e o smoke por URL
  falhar, o `force-with-lease` restaura o branch ao commit anterior,
  removendo artefatos, assinaturas, chaves e `SHA256SUMS` novos. Falha na
  fase 2 ou no smoke pós-promoção também restaura o commit anterior (as
  duas fases são desfeitas juntas). `keys/` append-only vale para
  publicações verdes e rotação, não para transação falha.

## Assinatura por formato

- **Pacotes no build (`pipeline-package-build.sh`):**
  - `packaging/nfpm.yaml` ganha os blocos `deb.signature`, `rpm.signature` e
    `apk.signature`, com `key_file` vindo de variável de ambiente expandida
    pelo nfpm (`${NFPM_SIGN_KEY_FILE}` / `${NFPM_APK_KEY_FILE}`) apontando
    para arquivo temporário absoluto; APK com o `key_name` literal
    `nervature-apk-<16hex>.rsa.pub` da chave ativa, deb `type: origin` e
    `method: debsign`.
  - A biblioteca materializa as chaves, exporta as variáveis só na chamada
    do nfpm e, depois de cada formato, **verifica a assinatura** (o nfpm
    gera pacote unsigned com rc=0 se `key_file` expandir vazio):
    - deb: `ar t` contém `_gpgorigin`; instalação local smoke segue igual;
    - rpm: smoke local em container limpo importa a pública e roda
      `rpm --checksig` (e a instalação); rpm unsigned falha;
    - apk: smoke local roda `apk verify --keys-dir` com a pública e
      instala; unsigned falha;
    - pacman: o build gera `.pkg.tar.zst.sig` destacado (gpg `--detach-sign
      --no-armor`) ao lado do pacote em `PIPELINE_PACKAGE_DIR` e verifica
      `gpg --verify` no próprio executor; o `packages.json` registra o
      arquivo e SHA256 da assinatura lado a lado do artefato.
  - Ausência/invalidez de chave ou passphrase falha antes de gerar
    artefato (código 64 se env ausente; 1 se import/assinatura/verificação
    falhar), sem stdout JSON.

- **Metadados no publish e no prune (`lib/pipeline-package-signing.sh`):**
  uma biblioteca única concentra materialização de chaves, assinatura e
  verificação; os geradores de índice existentes continuam gerando os
  índices sem assinatura e os scripts chamam a biblioteca logo depois:
  - **APT:** assina cada `Release` (stable e prerelease) gerando
    `InRelease` (clearsign) e `Release.gpg` (detach armored).
  - **RPM:** assina cada `repomd.xml` gerando `repomd.xml.asc` (detach
    armored) depois de todo `createrepo_c` (publish e prune).
  - **APK:** assina `APKINDEX.tar.gz` com RSA/SHA1 no mesmo formato do
    `abuild-sign`: entrada
    `.SIGN.RSA.nervature-apk-<16hex>.rsa.pub` (tar ustar
    owner 0, cortado em 512 + múltiplo de 512) gzipada e prefixada ao
    índice original; verifica a assinatura antes de concatenar. Também
    corrige o layout real do repositório APK: estável em
    `apk/x86_64/` (índice e `.apk`) e prerelease em
    `apk/prerelease/<versão>/x86_64/`; o `apk` cliente anexa `/x86_64/` à
    URL do repositório e o layout plano atual fazia a instalação por URL
    falhar. O `nfpm` 2.43 emite `nervature_<pkgver>_x86_64.apk` com
    `.PKGINFO` (`pkgname`/`pkgver`, ex.: `pkgver = 1.15.0_beta.1`), mas o
    cliente Alpine busca `nervature-<pkgver>.apk`; o helper único
    `pkg_apk_canonical_name` lê o `.PKGINFO` (gzip/tar), valida
    `pkgname`/`pkgver` e o build publica apenas o nome canônico
    `<pkgname>-<pkgver>.apk` (smoke local, `packages.json` e JSON de saída),
    falhando nomeado se `.PKGINFO` faltar/for inválido. O prune descobre e
    valida o padrão canônico `apk/x86_64/nervature-*.apk` (incluindo o `_`
    do `pkgver` de prerelease do nfpm) e continua removendo o APK plano
    legado.
  - **pacman:** roda `repo-add` (sem `--sign`; o `repo-add` 7.0 instalado
    não oferece opção de embutir assinaturas de pacote no índice), depois
    assina com gpg destacado `nervature.db.tar.gz` e
    `nervature.files.tar.gz`; verifica `gpg --verify` em cada um. O
    `repo-add` cria aliases symlink `nervature.db`/`nervature.files` e o
    assinador `.db.sig`/`.files.sig`; eles são substituídos por **cópias
    regulares** dos mesmos conteúdos (`pkg_gen_pacman_repo` e
    `pkg_sign_pacman_repo_db`), porque o Git grava symlink e o
    `raw.githubusercontent.com`/Pages devolve o texto do target (ex.: 19
    bytes) em vez do DB/assinatura. `pkg_required_index_paths` e
    `SHA256SUMS` cobrem `.db`, `.db.sig`, `.files`, `.files.sig` além dos
    `.tar.gz`/`.tar.gz.sig`; `pkg_sign_verify_tree` exige arquivos regulares
    com conteúdo idêntico aos `.tar.gz`/`.tar.gz.sig` (rejeita symlink e
    mismatch). Não usa
    `repo-add --sign` (rc=0 com falha de assinatura). Os `.sig` de pacote
    vêm do build e são copiados para a árvore; o prune valida com
    `pkg_sign_verify_detached` o `.sig` do pacote pacman mantido antes de
    publicar.
  - **Migração do APK:** ao publicar/podar stable, os arquivos planos
    legados (`apk/nervature_*.apk`, `apk/APKINDEX.tar.gz`) são removidos
    junto da promoção após o smoke verde (o rollback por commit anterior
    cobre); prerelease não toca subtree estável.

## Árvore publicada, manifesto e smoke

- `SHA256SUMS` e `pkg_manifest_files` passam a cobrir todos os arquivos
  regulares publicados em `apt/`, `rpm/`, `apk/`, `pacman/`, `keys/` e
  `index.html` (incluindo `InRelease`, `Release.gpg`, `repomd.xml.asc`,
  `.sig` e chaves públicas).
- `pkg_required_index_paths` / validação de árvore exigem, por canal, os
  índices e suas assinaturas, as chaves públicas e os `.sig` do pacman;
  verificação criptográfica local é feita pela biblioteca de assinatura
  (gpg verify / openssl verify) antes de qualquer push.
- **Publish stable em duas fases:** fase 1 continua publicando só
  artefatos + `SHA256SUMS`, mas agora leva também `keys/` e os `.sig`
  lado a lado dos pacotes (para o smoke por URL verificar assinatura); a
  fase 2 promove índices assinados, `index.html`, `keys/` e `SHA256SUMS`
  só depois do smoke verde. `stage_paths` inclui `keys` e os caminhos de
  assinatura. Prerelease faz um commit normal com árvore assinada e
  preserva o subtree estável; `keys/` pode ser criado/atualizado nos dois
  canais (material de confiança compartilhado).
- **Prune:** preserva `keys/`, copia/remove `.sig` junto dos pacotes
  removidos, re-assina os quatro índices regenerados, valida árvore e
  assinaturas antes do push, e mantém a lista de removidos.
- **Smoke:**
  - build/local: verificação de assinatura por formato descrita acima +
    instalação existente, sem flags de confiança cega;
  - publish/prune por URL: instala de verdade pelo repositório publicado
    em container limpo, importando as chaves de
    `${URL_BASE}/keys/...`:
    - APT: `deb [signed-by=/etc/apt/keyrings/nervature.asc] ...`;
    - RPM: `gpgcheck=1`, `repo_gpgcheck=1`,
      `gpgkey=${URL_BASE}/keys/nervature-<keyid>.asc` (nome real da chave
      ativa);
    - APK: `/etc/apk/keys/nervature-apk-<16hex>.rsa.pub` e repositório sem
      `--allow-untrusted`;
    - pacman: chave importada/locally signed e
      `SigLevel = Required DatabaseOptional`, sem `SigLevel = Never`.
  - Casos negativos de teste: chave ausente/inválida, pacote unsigned,
    índice unsigned, assinatura adulterada e pacote trocado após assinar
    devem falhar de forma nomeada; smoke nunca aceita `trusted=yes`,
    `gpgcheck=0`, `--allow-untrusted` ou `SigLevel = Never`.
- **index.html / docs:** textos e comandos de instalação passam a usar as
  chaves públicas e verificação ligada. Atualizar
  `nervature/packaging/README.md`, `nervature/README.md`,
  `media-stack/README.md`, `media-stack/executor/README.md` e
  `specs/media-stack/pipeline-publish-contract.md` (remover "unsigned;
  decisão separada"), com as ressalvas de fingerprint e rotação.

## Configuração e imagem do executor

- `scripts/events.json`: adicionar os quatro nomes de segredo ao `env` dos
  estágios build, publish e prune de `nervature-packages-release`.
  `docker-compose.hub.yml` repassa as quatro variáveis do ambiente do hub;
  `setup.sh` preserva os valores existentes do `.env`, grava-os no `.env`
  gerado e máscara no dump (como os demais tokens). `provision.yaml` e
  `nerv.json` não recebem esses nomes.
- `executor/Dockerfile`: adicionar `libarchive-tools` (`bsdtar`, exigido
  pelo `repo-add` real), `binutils` (`ar`), `gnupg` e `openssl` explícitos;
  `executor-image.test.sh` atualiza o inventário. Rebuild/deploy do
  `hub-executor:local` e carga das chaves no hub de produção ficam para o
  fechamento com ok explícito do operador; nunca tocar
  `hub-executor:trace-95538a3`.

## Testes e provas

- Atualizar seeds/fakes dos testes bash de pacotes (build, publish, prune)
  para chaves/assinaturas e cobrir antes/durante/depois, positivo e
  negativo:
  - build: env ausente falha antes; nfpm sem assinatura falha; sucesso
    gera os 4 pacotes assinados (deb `_gpgorigin`, rpm checksig, apk
    verify, pacman `.sig`), manifest com SHA256 e cleanup de temporários;
  - publish stable/prerelease: assinaturas e `keys/` presentes no commit
    certo; stable fase 1 não altera índices; promoção fase 2 leva índices
    assinados; prerelease não altera stable; falha de assinatura não
    empurra; smoke rejeita unsigned/adulterado; rollback restaura;
  - prune: preserva `keys/`, remove `.sig` órfão, re-assina índices,
    bloqueia versão referenciada, mantém versão mais recente;
  - vazamento: chave/passphrase não aparecem em stdout, stderr, argv,
    JSON de artefato nem arquivos temporários após exit;
  - config: pins de `events.json`/compose/setup/máscara e teste da imagem.
- Testes reais de integração com chaves efêmeras e ferramentas reais
  (`gpg`, `openssl`, `nfpm`, `repo-add`, `apk`, `createrepo_c`,
  `dpkg-scanpackages`, containers limpos) provam instalação assinada e
  recusa de pacote/índice adulterado nos 4 formatos.
- Fechamento: rodar a suíte afetada, revisão separada, atualizar
  `TODO.md` e o contrato/specs. O deploy no hub de produção (executor novo
  + `.env` com as chaves + execução real da pipeline de pacotes) só ocorre
  após relatório e ok explícito do operador.

## Riscos e mitigações

- `nfpm`/`repo-add` fail-open na assinatura: mitigado por exigir envs e
  verificar cada assinatura explicitamente antes de público/artefato.
- Chave em env do hub é visível a quem controla o host/hub (mesmo modelo
  dos tokens atuais); mitigado por chave dedicada/passphrase, arquivos
  temporários 0600, sem argv/log/repo, e por não reutilizar chave pessoal.
- `gnupg`/agente não interativo: não usar `repo-add --sign`; gpg com
  `--batch --pinentry-mode loopback --passphrase-fd`.
- Layout APK plano atual não funcionava por URL: corrigido no mesmo
  desenho porque a prova de índice assinado exige instalação pelo repo.
- Rotação: chaves sem expiração para não quebrar releases não assistidos;
  procedimento documentado com sobreposição de públicas e re-assinatura.
