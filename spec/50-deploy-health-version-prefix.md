# Spec 50 — deploy health gate aceita versão com `v` equivalente

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Contexto
O run 1163 da pipeline `liveplay-release` (release 0.6.18, commit
`aecac958c0627d86c7a8759bad2d2dbd0e79eb8f`) passou `checkout`, `gates`, `build`, `publish`,
`smoke` (102/102 checks locais; throttle ok com fixture 40 s e `HLS_THROTTLE_AHEAD=2`) e
`promote` (`latest` já aponta para `sha256:62341a9c...`), mas falhou no `deploy` com exit 21:

```
deploy: healthcheck wait (...) reason=health-version-mismatch expected=0.6.18 got=v0.6.18
```

O rollback restaurou `ghcr.io/ravileal/liveplay:v0.6.17`; o host segue em 0.6.17.

Causa: o artefato publicado carrega `.version` sem prefixo (`0.6.18`, de `VERSION`), enquanto o
`media-stack` exporta `PLAYER_VERSION=v0.6.18` (tag exata do compose) para o container, e o
liveplay reporta esse env em `/api/health` (decisão documentada em `docker-compose.player.yml`:
"o MESMO valor da tag, para o health nunca nomear uma release diferente da que esta' rodando").
`DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1` copia `art_version` cru para
`DEPLOY_HEALTH_EXPECT_VERSION` e o gate compara string exata. Sem normalizar o prefixo `v`,
qualquer release estável do liveplay falha o health gate no deploy.

## Contrato
1. `executor/scripts/deploy.sh` — em `health_sample_valid`, a comparação de
   `DEPLOY_HEALTH_EXPECT_VERSION` com o `.version` do JSON de health normaliza **um** prefixo
   `v` inicial em ambos os lados (`v0.6.18` equivale a `0.6.18`; `v0.6.18` continua diferente de
   `v0.6.17`/`0.6.17`). A normalização vale para `DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1` e para
   `DEPLOY_HEALTH_EXPECT_VERSION` explícito; versão ausente ou divergente continua falhando com
   `health-version-mismatch expected=<esperado> got=<atual>` (valores originais na mensagem) e
   exit 21/rollback como hoje. Nenhum outro comportamento do deploy muda (identidade, digest,
   prune, rollback).
2. `executor/tests/deploy.test.sh` — regressão pinada:
   - incluir `DEPLOY_HEALTH_VERSION_FROM_ARTIFACT` na lista de unset do `run_deploy`;
   - positivo `health-version-prefix-artifact`: serviço `player`, artefato publicado
     `version=0.7.0`, `DEPLOY_HEALTH_VERSION_FROM_ARTIFACT=1`, health
     `{"ok":true,"version":"v0.7.0"}` → exit 0, `healthcheck ok (new 1/1)`, `PLAYER_VERSION=v0.7.0`
     no up;
   - positivo `health-version-prefix-explicit`: `DEPLOY_HEALTH_EXPECT_VERSION=v0.8.0`, health
     `{"version":"0.8.0"}` → exit 0 (normalização simétrica);
   - negativo `health-version-prefix-mismatch`: mesmo artefato `0.7.0`, health `version=v0.7.1`
     → exit 21, stderr contém
     `health-version-mismatch expected=0.7.0 got=v0.7.1`, stdout vazio, rollback restaura imagem
     anterior;
   - manter todos os casos existentes verdes (incluindo `health-version-mismatch` atual).
3. Docs: `executor/README.md` (linha do estágio `deploy`) e `README.md` (seção de pipelines de
   release/executor) registram que a checagem de versão aceita prefixo `v` equivalente.

## Owner paths
- `executor/scripts/deploy.sh`
- `executor/tests/deploy.test.sh`
- `executor/README.md`
- `README.md`
- `spec/50-deploy-health-version-prefix.md`
- `TODO.md`

## Ban-list
- Não alterar `events.json`, compose, `.env`, `pipeline-gates.sh`, `pipeline-smoke-image.sh` nem
  outros scripts.
- Não tocar nos arquivos não commitados da worktree principal (`BACKLOG.md`, `nginx/nginx.conf`)
  nem em outras worktrees.
- Não fazer push, tag, merge, deploy, sync nem acionar pipeline.
- Não usar `git add -A`.

## Critério de aceite
- `bash executor/tests/deploy.test.sh` verde (contagem medida no run, 0 failures), com os novos
  casos RED antes do fix (rodar a suíte nova contra o `deploy.sh` de `939df5e` e medir >= 2
  failures nos casos novos).
- `bash -n executor/scripts/deploy.sh` e `bash -n executor/tests/deploy.test.sh` limpos;
  `git diff --check` limpo.
- Um único commit novo na branch `fix/deploy-health-version-v` acima de `939df5e`, apenas os
  owner paths.
- Relatório cita hash do commit, provas RED/GREEN medidas e `git show --stat`.

## Resultado

- Testes RED antes do fix (`bash executor/tests/deploy.test.sh` contra o `deploy.sh` de
  `939df5e`): `173/179 checks passed`, 6 failures, exit 1 —
  `health-version-prefix-artifact` saiu 21 com
  `health-version-mismatch expected=0.7.0 got=v0.7.0` e `health-version-prefix-explicit` saiu 21
  com `health-version-mismatch expected=v0.8.0 got=0.8.0`; o negativo
  `health-version-prefix-mismatch` já passava.
- Fix em `executor/scripts/deploy.sh`: em `health_sample_valid`, a comparação de versão passa a
  normalizar um prefixo `v` inicial em ambos os lados via `sub("^v"; "")` no jq; a mensagem de
  divergência continua com `DEPLOY_HEALTH_EXPECT_VERSION` e `.version` originais. Nenhum outro
  caminho do deploy mudou; cabeçalho documenta a equivalência.
- Testes em `executor/tests/deploy.test.sh`: `DEPLOY_HEALTH_VERSION_FROM_ARTIFACT` entrou na
  lista de unset do `run_deploy`; novos casos `health-version-prefix-artifact` (player, artefato
  `0.7.0`, health `v0.7.0` → exit 0, `healthcheck ok (new 1/1)`, `PLAYER_VERSION=v0.7.0` no up),
  `health-version-prefix-explicit` (`DEPLOY_HEALTH_EXPECT_VERSION=v0.8.0` vs health `0.8.0` →
  exit 0) e `health-version-prefix-mismatch` (artefato `0.7.0` vs health `v0.7.1` → exit 21,
  stderr com `health-version-mismatch expected=0.7.0 got=v0.7.1`, stdout vazio, rollback restaura
  `ghcr.io/ravileal/liveplay:v0.6.17` e a imagem anterior).
- GREEN medido (`bash executor/tests/deploy.test.sh`): `179/179 checks passed`, 0 failures,
  exit 0.
- `bash -n` limpo em `executor/scripts/deploy.sh` e `executor/tests/deploy.test.sh`;
  `git diff --check` limpo; `executor/README.md` e `README.md` atualizados; commit único na
  branch `fix/deploy-health-version-v` com caminhos explícitos (sem push/merge/deploy).
