# Spec 49 — smoke do liveplay: fixture longo e throttle compatível com o HLS

Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

## Contexto
O run 1161 da pipeline `liveplay-release` passou `checkout`, `gates`, `build` e `publish`
(imagem `ghcr.io/ravileal/liveplay@sha256:62341a9cce848db56a0424812d2ea854fe5e2ccfd3c375bdb85a2ca1dae03ad0`)
e falhou no `smoke` com:

```
smoke-image: FAIL throttle: ffmpeg was not paused by HLS throttle (counts: 0 0)
```

Reprodução local com a mesma imagem, o `pipeline-smoke-image.sh` e o ffmpeg estático 7.0.2 do
executor (`hub-executor:local`) mostrou a causa:
- o fixture padrão tem 16 s (4 segmentos de 4 s) e, por ser arquivo local completo, o liveplay
  transcode sem `-re`; o encode inteiro terminou em ~0,84 s, antes de o throttle ser avaliado;
  quando o smoke foi checar `/proc`, não havia mais ffmpeg (`0 0`);
- com `HLS_THROTTLE_AHEAD=1` e `requested_segment=-1`, o throttle pode pausar o ffmpeg com só
  1 segmento produzido; o smoke espera `HLS_MIN_SEGMENTS=2` antes de pedir o primeiro segmento,
  o que trava o HLS até o timeout (o pedido do segmento é que gera a demanda para retomar).

Validação local da hipótese (mesma imagem/ffmpeg): fixture de 40 s (~2,17 s de encode, 10
segmentos) com `HLS_THROTTLE_AHEAD=2` passou todos os checks; fixture de 16 s continuou falhando
em `throttle` (`0 0`). A imagem 0.6.18 em si está OK: o smoke do próprio liveplay usa fixture de
40 s e `HLS_THROTTLE_AHEAD=3`.

## Contrato
1. `executor/scripts/pipeline-smoke-image.sh`:
   - default de `PIPELINE_SMOKE_FIXTURE_SECONDS` passa de `16` para `40` (limite `1..120` e
     override por env preservados);
   - o container do perfil `liveplay` recebe `-e HLS_THROTTLE_AHEAD=2` (em vez de `1`),
     mantendo `HLS_THROTTLE_RESUME=0` e os demais envs; comentário no bloco explica que o
     limiar acompanha `HLS_MIN_SEGMENTS=2` para o throttle não pausar antes de o smoke ter
     os segmentos exigidos;
   - cabeçalho do script atualizado (fixture 40 s e `HLS_THROTTLE_AHEAD=2`).
2. Nenhum outro comportamento do script muda: checks, artefato, exit codes, cleanup e perfis
   `nervature`/`anideck`/`generic` ficam iguais.
3. `README.md`: nota curta na seção de pipelines de release/executor sobre o fixture de 40 s e o
   throttle do smoke liveplay.

## Testes (regressão pinada)
Em `executor/tests/pipeline-smoke-image.test.sh`:
- atualizar a asserção do caso positivo `liveplay-ok` para exigir `-e HLS_THROTTLE_AHEAD=2`
  (e não `=1`);
- adicionar caso positivo `liveplay-default-fixture` que roda o perfil liveplay com
  `PIPELINE_SMOKE_FIXTURE_SECONDS=` (vazio → default do script), espera exit 0 e afirma no log
  do ffmpeg fake `duration=40` e no log do docker fake `-e HLS_THROTTLE_AHEAD=2`;
- manter todos os casos existentes verdes (inclusive o override real de fixture com
  `PIPELINE_SMOKE_FIXTURE_SECONDS=1`).

## Owner paths
- `executor/scripts/pipeline-smoke-image.sh`
- `executor/tests/pipeline-smoke-image.test.sh`
- `README.md`
- `spec/49-smoke-liveplay-throttle.md`
- `TODO.md`

## Ban-list
- Não alterar `events.json`, compose, `.env`, `pipeline-gates.sh` nem outros scripts.
- Não tocar nos arquivos não commitados da worktree principal (`BACKLOG.md`, `nginx/nginx.conf`)
  nem em outras worktrees.
- Não fazer push, tag, merge, deploy, sync nem acionar pipeline.
- Não usar `git add -A`.

## Critério de aceite
- `bash executor/tests/pipeline-smoke-image.test.sh` verde (contagem medida no run, 0 failures),
  com os novos casos RED antes do fix.
- `bash -n executor/scripts/pipeline-smoke-image.sh` e `bash -n executor/tests/pipeline-smoke-image.test.sh`
  limpos; `git diff --check` limpo.
- Default `PIPELINE_SMOKE_FIXTURE_SECONDS=40`, override preservado, `HLS_THROTTLE_AHEAD=2`.
- Um único commit novo na branch `fix/smoke-liveplay-throttle` acima de `0395312`, apenas os
  owner paths.
- Relatório cita hash do commit, provas RED/GREEN medidas e `git show --stat`.

## Resultado

- Testes RED antes do fix (`bash executor/tests/pipeline-smoke-image.test.sh`): `99/102 checks
  passed`, 3 failures, exit 1 — `liveplay-ok: missing liveplay container env` (sem
  `HLS_THROTTLE_AHEAD=2`), `liveplay-default-fixture: ffmpeg argv` com `duration=16` e
  `liveplay-default-fixture: missing HLS_THROTTLE_AHEAD=2`.
- Fix em `executor/scripts/pipeline-smoke-image.sh`: default de `PIPELINE_SMOKE_FIXTURE_SECONDS`
  16 → 40 (limite 1..120 e override preservados); container do perfil `liveplay` recebe
  `-e HLS_THROTTLE_AHEAD=2` com comentário explicando o alinhamento com `HLS_MIN_SEGMENTS=2`;
  cabeçalho atualizado.
- Testes em `executor/tests/pipeline-smoke-image.test.sh`: `liveplay-ok` exige
  `-e HLS_THROTTLE_AHEAD=2` e rejeita `=1`; novo caso positivo `liveplay-default-fixture` com
  `PIPELINE_SMOKE_FIXTURE_SECONDS=` vazio afirma exit 0, `duration=40` no ffmpeg fake e
  `-e HLS_THROTTLE_AHEAD=2` no docker fake.
- GREEN medido (`bash executor/tests/pipeline-smoke-image.test.sh`): `102/102 checks passed`,
  0 failures, exit 0 (inclui `liveplay-real-fixture` com override de 1 s).
- `bash -n` limpo nos dois scripts; `git diff --check` limpo; README e TODO atualizados; commit
  único na branch `fix/smoke-liveplay-throttle` com caminhos explícitos (sem push/merge/deploy).
