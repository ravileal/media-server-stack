# Spec 51 — prune de imagens: tag em outro repositório não é referência ao pacote

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Contexto
O run 1165 da pipeline `liveplay-release` (release 0.6.18, commit
`aecac958c0627d86c7a8759bad2d2dbd0e79eb8f`) passou `checkout`, `gates`, `build`, `publish`,
`smoke`, `promote` e `deploy` (container `anime2-player` recriado em
`ghcr.io/ravileal/liveplay:v0.6.18`, imagem `sha256:62341a9c...`, health ok), e falhou no
`prune` com exit 1:

```
prune-images: reference in use: v0.6.11 (version id 1701912428); refusing prune
```

Causa: `PIPELINE_PRUNE_REFERENCE_CMD` lê todos os containers do host
(`docker inspect --format '{{.Config.Image}} {{.Image}}' $(docker ps -aq)`). Existe um container
antigo parado do projeto `plex` (`/player`, `ExitCode 137`, imagem local `liveplay:v0.6.11`,
criado em 2026-12-05) que não pertence ao stack `anime2` e não usa o pacote GHCR. O matcher de
tag do `pipeline-prune-images.sh` aceita qualquer token com sufixo `:$tag`
(`[[ "$token" == *":$tag" ]]`), então `liveplay:v0.6.11` (outro repositório, tag local) bloqueia
a remoção da versão GHCR `ghcr.io/ravileal/liveplay:v0.6.11`, que é um artefato diferente.
A tag `v0.6.18` e `latest` do git ainda não foram publicadas porque o estágio `tag` depende do
`prune`; o container em produção já está em 0.6.18 e o rollback está preservado.

Não tocar no container/stack `plex` (prod de outro stack): a correção é no matcher de
referências do prune.

## Contrato
1. `executor/scripts/pipeline-prune-images.sh` — na prova de referência em uso:
   - tag continua bloqueando quando o token é a tag nua (`v1.2.0`, fail-closed como hoje) ou
     quando é exatamente o ref do pacote (`$REPO:$tag`, ex.:
     `ghcr.io/ravileal/liveplay:v1.2.0`); a comparação de sufixo `*:$tag` de repositório
     estrangeiro (ex.: `liveplay:v1.2.0`, `ghcr.io/other/app:v1.2.0`) deixa de casar;
   - referência por digest (`$token = $cdigest` ou `*@$cdigest`) permanece igual (digest
     identifica o mesmo conteúdo em qualquer prefixo);
   - todo o resto do contrato de prune (evidências verdes, rollback opcional, fail-closed sem
     referências, saída/exit codes) fica igual.
2. `executor/tests/pipeline-prune-images.test.sh` — regressão pinada:
   - positivo `ref-foreign-repo`: com referências `liveplay:v1.2.0` e
     `ghcr.io/other/service:v1.2.0` (tags de outros repos), o prune com `BASE_ENV` sai 0,
     `passed:true`, `result:"pruned"`, remove `[100,101,102]` e não emite `reference in use`;
   - manter os casos existentes (`ref-tag-env` com `$REPO:$tag`, `ref-tag-file`,
     `ref-tag-cmd` com tag nua, `ref-digest`) verdes;
   - adicionar caso negativo explícito `ref-own-repo-tag` já coberto por `ref-tag-env`; se
     quiser mais um, use o mesmo `REPO` com outra tag/variante — não alterar a semântica.
3. Docs: `executor/README.md` (seção de pipelines/release ou descrição do prune) e `README.md`
   registram que referência por tag só bloqueia tag nua ou `$REPO:$tag` do pacote; outro
   repositório com a mesma tag não bloqueia, digest continua bloqueando.

## Owner paths
- `executor/scripts/pipeline-prune-images.sh`
- `executor/tests/pipeline-prune-images.test.sh`
- `executor/README.md`
- `README.md`
- `spec/51-prune-reference-repo-scope.md`
- `TODO.md`

## Ban-list
- Não alterar `events.json`, compose, `.env`, `pipeline-gates.sh`, `pipeline-smoke-image.sh`,
  `deploy.sh` nem outros scripts.
- Não tocar nos arquivos não commitados da worktree principal (`BACKLOG.md`, `nginx/nginx.conf`),
  em outras worktrees, nem em containers/imagens/stack do host (`plex` incluído).
- Não fazer push, tag, merge, deploy, sync nem acionar pipeline.
- Não usar `git add -A`.

## Critério de aceite
- `bash executor/tests/pipeline-prune-images.test.sh` verde (contagem medida no run, 0 failures),
  com o novo caso RED antes do fix (rodar a suíte nova contra o `pipeline-prune-images.sh` de
  `77b3401` numa cópia temporária e medir a falha de `ref-foreign-repo`).
- `bash -n executor/scripts/pipeline-prune-images.sh` e
  `bash -n executor/tests/pipeline-prune-images.test.sh` limpos; `git diff --check` limpo.
- Um único commit novo na branch `fix/prune-reference-repo` acima de `77b3401`, apenas os owner
  paths.
- Relatório cita hash do commit, provas RED/GREEN medidas e `git show --stat`.

## Resultado
- RED medido: suíte nova contra `executor/scripts/pipeline-prune-images.sh` de `77b3401` em
  cópia temporária (`/tmp/opencode/s51-red`) → `91/95 checks passed`, 4 failures, exit 1;
  `ref-foreign-repo` saiu 1 com `reference in use: v1.2.0 (version id 102)` e stdout vazio;
  `ref-own-repo-tag` já bloqueava (exit 1).
- GREEN medido: `bash executor/tests/pipeline-prune-images.test.sh` → `95/95 checks passed`,
  0 failures, exit 0.
- Fix: em `pipeline-prune-images.sh` o match de tag compara o token (sem prefixo `VAR=`) com a
  tag nua ou `$REPO:$tag`; o sufixo `*:$tag` de repositório estrangeiro deixou de casar; o match
  de digest ficou inalterado.
- `bash -n executor/scripts/pipeline-prune-images.sh` e
  `bash -n executor/tests/pipeline-prune-images.test.sh` sem saída; `git diff --check` limpo.
- Docs: `README.md` e `executor/README.md` registram a regra; commit único na branch
  `fix/prune-reference-repo` com os owner paths.
