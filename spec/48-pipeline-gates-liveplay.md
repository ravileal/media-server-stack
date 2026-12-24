# Spec 48 — pipeline-gates compatível com o layout do liveplay

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Contexto
O run 1157 da pipeline `liveplay-release` falhou no estágio `gates` (`pnpm install failed`). O
`pipeline-gates.sh` assume `package.json`/`pnpm-lock.yaml` na raiz e o container `node:26-slim`
não traz `pytest`, `git` nem `ffmpeg`. O repo `liveplay` não tem `package.json` raiz; o gate dele
roda `node scripts/gate.sh` e precisa de:
- `pytest` (testes Python em `test/`),
- `git` (testes de `scripts/release.sh`),
- `ffmpeg`/`ffprobe` (testes de extração real de legenda),
- identidade git configurada (os testes criam commits em repo temporário),
- `esbuild` instalado em `packages/player-ui` (devDependency do pacote).

Receita validada em container `node:26-slim` no commit `aecac95` do liveplay:
`apt-get install sqlite3 python3 python3-pytest jq curl git ffmpeg` + `npm --prefix
packages/player-ui install --no-audit --no-fund` + envs `GIT_AUTHOR_*`/`GIT_COMMITTER_*` →
`GATE: PASS 534 tests (pytest 333, node 201)`.

## Contrato
1. Em `executor/scripts/pipeline-gates.sh`, o container do estágio `gates` instala no apt:
   `sqlite3 python3 python3-pytest jq curl git ffmpeg` (substitui a lista atual).
2. O `docker run` do estágio `gates` exporta identidade git não-secreta para os testes:
   `-e GIT_AUTHOR_NAME=Pipeline Gate -e GIT_AUTHOR_EMAIL=pipeline-gate@localhost
   -e GIT_COMMITTER_NAME=Pipeline Gate -e GIT_COMMITTER_EMAIL=pipeline-gate@localhost`
   (valores fixos, sem dados do host).
3. Instalação de dependências Node dentro do container de gates:
   - se existir `package.json` na raiz: mantém o caminho atual (versão de `packageManager` ou
     `10.33.2`, `npm install -g pnpm@...`, `pnpm install --frozen-lockfile --reporter=silent`);
   - se existir `packages/player-ui/package.json`: roda
     `npm --prefix packages/player-ui install --no-audit --no-fund` (saída suprimida; em falha
     imprime `npm install packages/player-ui failed` em stderr e sai 1);
   - sem `package.json` raiz, o `pnpm install` NÃO roda (o repo liveplay não deve falhar nele).
4. O restante do contrato do script permanece: artefato `source` ecoado inalterado em stdout,
   saída do gate em stderr, códigos de saída 0/64/1, credencial só via `GIT_CONFIG_*` por nome.
5. Atualizar o cabeçalho do script documentando o suporte ao layout sem `package.json` raiz e as
   ferramentas do container de gates.

## Testes (regressão pinada)
Em `executor/tests/pipeline-gates.test.sh`, adicionar casos que falham antes do fix e passam
depois:
- comando do container de gates inclui `python3-pytest`, `git` e `ffmpeg` no apt;
- `docker run` do gate recebe as 4 envs `GIT_AUTHOR_NAME`, `GIT_AUTHOR_EMAIL`,
  `GIT_COMMITTER_NAME`, `GIT_COMMITTER_EMAIL` como `-e NOME=valor` (ou `-e NOME`);
- comportamento por layout (pode extrair o script `sh -c` do argv do fake docker e executá-lo com
  `apt-get`/`node`/`npm`/`pnpm` falsos em PATH, em diretórios temporários): raiz sem
  `package.json` e com `packages/player-ui/package.json` → `npm --prefix packages/player-ui
  install` roda, `pnpm install` não roda; raiz com `package.json` → `pnpm install` roda; sem
  nenhum dos dois → nenhum install roda; `scripts/gate.sh` roda nos três e o exit propaga.
- Manter todos os casos existentes verdes.

## Owner paths
- `executor/scripts/pipeline-gates.sh`
- `executor/tests/pipeline-gates.test.sh`
- `README.md` (nota curta na seção de pipelines de release/executor sobre o suporte do gates ao liveplay)
- `spec/48-pipeline-gates-liveplay.md` (atualizar Resultado/provas com saídas medidas)
- `TODO.md` (seção do spec 48, status `pending` → `in progress` → `done` na mesma ação)

## Ban-list
- Não alterar `executor/scripts/pipeline-cargo-gates.sh`, `events.json`, compose, `.env` nem
  outros scripts.
- Não tocar nos arquivos não commitados da worktree principal (`BACKLOG.md`, `nginx/nginx.conf`)
  nem em outras worktrees.
- Não fazer push, tag, merge, deploy, sync ou acionar pipeline.
- Não usar `git add -A`.

## Critério de aceite
- `bash executor/tests/pipeline-gates.test.sh` verde (contagem medida no run, 0 failures),
  incluindo os novos casos RED antes do fix.
- `bash -n executor/scripts/pipeline-gates.sh` e `bash -n executor/tests/pipeline-gates.test.sh`
  limpos; `git diff --check` limpo.
- Comando do gate passa a instalar os pacotes e identidade indicados; raiz sem `package.json`
  não executa `pnpm install`.
- Um único commit novo na branch `fix/gates-liveplay` acima de `6b73aca`, apenas os owner paths.
- Relatório cita hash do commit, provas RED/GREEN medidas e `git show --stat`.

## Resultado

- Testes RED antes do fix (`bash executor/tests/pipeline-gates.test.sh`): `38 checks, 8 failures`,
  exit 1 — falhas em `gates-tools` (apt sem `python3-pytest`/`git`/`ffmpeg`), `gates-identity`
  (envs `GIT_AUTHOR_*`/`GIT_COMMITTER_*` ausentes), `layout-liveplay` (npm de `packages/player-ui`
  ausente e `pnpm install` rodando sem `package.json` raiz), `layout-neither` (`pnpm install`
  rodando) e `layout-npm-fails` (sem exit 1 nem mensagem de falha).
- Fix em `executor/scripts/pipeline-gates.sh`: apt baseline
  `sqlite3 python3 python3-pytest jq curl git ffmpeg`; `-e` de identidade git fixa
  (`Pipeline Gate` / `pipeline-gate@localhost`) no `docker run` do gate; `package.json` raiz →
  caminho pnpm atual; senão `packages/player-ui/package.json` → `npm --prefix packages/player-ui
  install --no-audit --no-fund` com saída suprimida e erro nomeado; nenhum dos dois → nenhum
  install; `scripts/gate.sh` sempre roda e propaga o exit. Cabeçalho atualizado.
- GREEN medido (`bash executor/tests/pipeline-gates.test.sh`): `38 checks, 0 failures`, exit 0.
- `bash -n executor/scripts/pipeline-gates.sh` e `bash -n executor/tests/pipeline-gates.test.sh`
  limpos; `git diff --check` limpo.
- README (seção de pipelines de release) e TODO atualizados; commit único na branch
  `fix/gates-liveplay` com caminhos explícitos (sem push/merge/deploy).
