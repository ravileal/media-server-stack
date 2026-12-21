# 43 — Deploy por digest/health/rollback e self-deploy do hub (F1.2/F1.4/F1.8)

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar. Contexto:
`/home/ravi/projects/specs/media-stack/pipeline-rollout-plan.md` (rev. 6) e
`/home/ravi/projects/specs/media-stack/pipeline-publish-contract.md` (seção 3.1
sobre `deploy.sh`, `pipeline-restart-hub.sh`, `hub-deploy.sh`,
`pipeline-sync-stack.sh` e executor/Dockerfile). Nesta worktree/branch
`feat/pipeline-deploy`:
- `executor/scripts/deploy.sh`: suportar artefato publicado por serviço
  (`anideck`→ANIME_IMAGE, `player`→PLAYER_IMAGE/versão/digest, `hub`→HUB_IMAGE;
  variável/mapa explícito), validar `remote_digest`/referência imutável e
  confirmar após `pull`/`up` que o container/imagem rodando casa com o
  artefato; health gate com asserção de payload/JSON (ex.: AniDeck `/health`
  exige status/db/hub ok, não só HTTP 200); rollback restaura ref/digest
  anterior, re-verifica health e digest do container restaurado; prune local usa
  repo do serviço e nunca antes do verde; saída/exit codes nomeados;
- `executor/scripts/pipeline-restart-hub.sh` e `hub-deploy.sh`: release/ref
  aceita apenas imutável/digest (não `:local` como prova de release), checar
  `/ready`/`/health` version contra esperado; self-deploy do hub usa
  `hub-deploy.sh gate → snapshot → apply` com backup/sha256/rollback;
- `executor/scripts/pipeline-sync-stack.sh` e `executor/Dockerfile`: sincronizar
  novos scripts de pipeline/pacote ao stack sem tocar tag fixada
  `hub-executor:trace-95538a3`; ferramentas de build de pacotes (nfpm/dpkg/
  createrepo/APK/pacman) disponíveis/orquestradas no executor conforme contrato;
- testes: ampliar `executor/tests/deploy.test.sh`, `pipeline-restart-hub.test.sh`,
  `hub-deploy.test.sh`, `pipeline-sync-stack.test.sh` e novos; negativos de
  digest divergente apesar de health 200, health JSON down, rollback com digest
  errado, referência `:local` rejeitada, prune bloqueado, self-deploy falho
  restaura estado.
Não alterar `scripts/events.json`, `setup.sh`, `provision.yaml`, compose nem
scripts de publish/smoke/promote/prune/pacote (outra frente). Rodar testes,
commitar caminhos explícitos na branch, sem push/merge/deploy. BAN-LIST:
`git add -A`, `/opt/stacks`, segredos, deploy real.


## Resultado medido (review fix)

- `hub-deploy.sh`: fingerprint esperado (`StartedAt`/restarts/binary sha) atualizado no state após apply verde e rollback OK; `hub-deploy.test.sh` 183/0 (RED 180/5 com dois ciclos no mesmo state dir falhando em drift 11).
- `executor/Dockerfile`: build real `--no-cache` (tag temporária `hub-executor:verify-43b`) rc=0, ID/digest `sha256:d7b669fda2b8145ed3a063c3ae10f79e9c983b4efa3a55ebc9445a2b93189ca8`; `docker run` rc=0 com nfpm/dpkg-scanpackages/createrepo_c/apk/repo-add(com makepkg)/cargo/gzip/docker/jq/curl/node/python3; `hub-executor:local` intacto e `trace-95538a3` ausente antes/depois; tag temporária removida.
