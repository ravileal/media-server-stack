# Background Episode Translation (media-stack side) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Entregar tradução em background confiável: escolher a legenda de diálogo certa (embutida ou externa), nunca abortar por falha isolada de fala, adiar sem espaço, persistir a fila com retry/backoff, limpar órfãos e publicar o translator atualizado pela pipeline do hub.

**Architecture:** `translator/subtitle_source.py` concentra seleção/validação; `scripts/translate-episode.sh` usa o helper, rascunho em `/work`, preflight de espaço (rc=5), QA por fala com fallback e códigos de saída explícitos; `translator/app.py` troca `queue.Queue` por SQLite em `/state/translator.db` com worker único, prioridade, backoff e varredura de órfãos; `deploy.sh`/`pipeline-build.sh`/`pipeline-smoke-image.sh`/`pipeline-sync-stack.sh` + `events.json` entregam a imagem local pela pipeline `translator-release` com smoke funcional e rollback.

**Tech Stack:** Python 3.12 stdlib (+ ctranslate2/sentencepiece/pysubs2/Argos no container), Bash, ffmpeg/ffprobe, SQLite, Docker Compose, event-hub pipeline engine.

**Spec:** `/home/ravi/projects/AniDeck/docs/superpowers/specs/2026-12-25-background-episode-translation-design.md` (seções 1–4 e 6; critérios 1–4 e 7).

## Global Constraints

- Trabalhar em worktree `~/projects/.worktrees/media-stack-translation`, branch `feat/background-translation`; um escritor por worktree; nunca commitar em `main`.
- Toda task começa lendo `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro; teste primeiro (RED medido antes do fix), depois implementação, teste GREEN e commit com caminhos explícitos.
- Não tocar nas worktrees `liveplay-item4`/`liveplay-item5`, nem no stack Plex, nem em `/opt/stacks/anime2` durante desenvolvimento; deploy só pela pipeline do hub.
- Não tocar nas alterações pré-existentes `BACKLOG.md` e `nginx/nginx.conf` (outra frente).
- `docker compose`/`docker build` são dev/test apenas; produção só via pipeline. Imagens `hub-executor:trace-95538a3` e `hub-executor:local` nunca são podadas/retaggeadas.
- A faixa PT-BR fica **embutida no MKV**; não criar sidecar `.srt`/`.vtt`.
- Segredos nunca em argv/URL/log/artefato.
- Docs vivos (`README.md`, `executor/README.md`, `docs/` se existirem) atualizados no mesmo branch quando o comportamento mudar.

## Review Focus

- `has_pt` e `no_translatable_subtitle` só saem como `skipped` terminal; `original_replaced` é `skipped` mas o AniDeck o trata como não-terminal.
- Nenhuma fala isolada reprovada aborta o episódio; só `qa_systemic` (0 sucessos ou >50% fallback com >=5) sai rc=6 sem alterar o MKV.
- Sem espaço (preflight ou rc=5) nunca escreve no MKV; `no_space` não consome tentativa de falha e segue o backoff 15m→1h→6h→12h.
- Restart do translator não perde fila; `running` volta para `queued`; job terminal com mesmo fingerprint não é re-enfileirado; pedido novo em `deferred`/`failed` sobe prioridade e reagenda para agora.
- Limpeza de órfãos nunca remove o temp de um job ativo (só arquivos >6h; rascunho >24h).
- `deploy.sh` com artefato local não faz `compose pull` e confirma identidade pelo `local_image_id`; rollback mantém a imagem anterior.
- Smoke `translator` falha fechado se não houver fixture, evento `ok` ou faixa PT no MKV.
- O compose de produção converge para o do repo (sem IP fixo; alias `translator` e volumes de estado/rascunho).

---

### Task 1: Helper de seleção e validação de legenda

**Files:**
- Create: `translator/subtitle_source.py`
- Test: `translator/test-subtitle-source.py`

**Interfaces:**
- Consumes: nada (stdlib apenas).
- Produces:
  - `is_portuguese(lang: str | None, title: str | None = None) -> bool`
  - `is_text_codec(codec: str | None) -> bool`
  - `score_track(track: dict) -> int` (track = stream dict do `ffprobe -print_format json -show_streams`)
  - `candidates(streams: list[dict], video_path: str) -> dict` com `{"status": "has_pt"|"candidates"|"none", "candidates": [{"kind": "embedded"|"external", "stream_index": int|None, "path": str|None, "lang": str|None, "title": str|None, "score": int}]}`
  - `validate_content(texts: list[str]) -> bool`
  - `is_prose(text: str) -> bool`
  - CLI:
    - `python3 translator/subtitle_source.py select --video <path> [--ffprobe <bin>]` → JSON único `{"status":..., "candidates":[...]}`
    - `python3 translator/subtitle_source.py validate --file <path>` → `ok` (exit 0) ou `reject` (exit 1)
- Constantes: `PT_LANGS`, `TEXT_CODECS`, `COMMON_EN`, pesos de título e idioma conforme spec seção 1.

- [ ] **Step 1: Write the failing tests**

Create `translator/test-subtitle-source.py` (stdlib `unittest`, executa com `python3 translator/test-subtitle-source.py`):

- Caso DBZ S02E01: streams com 4 trilhas `eng` — `Basic Subtitles`, `Dubtitles`, `Stylized Subtitles`, `Songs/Signs/NEPs` — mais vídeo/áudio. `score_track`/`candidates` colocam `Basic Subtitles` primeiro; a trilha `Songs/Signs/NEPs` fica por último ou é descartada.
- `is_portuguese`: `por`, `pt`, `pt-br`, `ptbr`, `pob`, `pb`, `bra`, `portuguese`, `brazil` em tag ou título (`Português (BR)`), case-insensitive; não confunde `eng`.
- `is_text_codec`: aceita `subrip`, `ass`, `ssa`, `mov_text`, `webvtt`, `text`; rejeita `hdmv_pgs_subtitle`, `dvd_subtitle`, `dvb_subtitle`, `xsub`, `bin_data`.
- `forced` é descartado; `default` disposition soma +2; empate desempata por `nb_cues` (maior) e depois índice.
- `validate_content`: 10 cues de prosa inglesa com palavras comuns (`the`, `you`, `what`, ...) passa; 10 cues de romaji/letreiros (`RYUUKI`, `TENKAICHI`, linhas curtas) reprova; 3 cues de prosa reprova (<5); 60% de letreiros + 40% de diálogo com >=5 de prosa e >=25% passa; 30 cues de prosa mesmo com proporção <25% passa (>=20 cues).
- `candidates` com faixa PT de texto devolve `status="has_pt"`; só imagem/letreiro sem externa devolve `status="none"` com `detail`; com legenda externa `<stem>.en.srt` válida na pasta devolve candidata `kind="external"` após as embutidas; ignora `<stem>.pt-br.srt` e `<stem>.pt.srt`.
- `is_prose`: ≥3 palavras, ≥12 chars, ≥6 letras, ≤80% maiúsculas.

- [ ] **Step 2: Run test to verify it fails**

Run: `python3 translator/test-subtitle-source.py`
Expected: FAIL — `ModuleNotFoundError: No module named 'subtitle_source'`.

- [ ] **Step 3: Implement `translator/subtitle_source.py`**

- `probe_streams(video, ffprobe)` usa `subprocess.run([ffprobe, "-v", "error", "-print_format", "json", "-show_streams", video], ...)` e devolve `streams`.
- Pontuação: títulos normalizados em lowercase; tokens fortes +10 (`full`, `complete`, `dialogue`, `basic`), positivos +3 (`subtitle`, `subtitles`, `english`, `eng`, `default`), negativos fortes -10 (`signs`, `songs`, `nep`, `neps`, `op`, `ed`, `opening`, `ending`, `karaoke`, `romaji`, `honorifics`, `typeset`, `styled`, `stylized`, `commentary`, `lyrics`), `dubtitle` -4, `sdh`/`hearing impaired` -2; idioma `eng`/`en` +10, `und`/ausente 0, outro -5; `default` +2. Match por token/palavra (não substring dentro de outra palavra).
- Externas: mesma pasta do vídeo, stem do vídeo; padrões `<stem>.en.*`, `<stem>.eng.*`, `<stem>.english.*`, `<stem>.*` nas extensões `.srt`, `.ass`, `.ssa`, `.vtt`; exclui sufixos/títulos PT (usa `is_portuguese` no nome); ordena por score (inglesas explícitas primeiro).
- `validate_content`: para cada texto normalizado, `is_prose`; conta prosa, proporção, cues com `COMMON_EN` (`the`, `you`, `what`, `is`, `are`, `don't`, `it's`, `and`, `to`, `of`, `in`, `that`, `this`, `we`, `they`, `not`, `no`, `have`, `do`, `be`, `with`, `for`, `on`, `me`, `my`, `your`, `he`, `she`, `i`). Passa se `prosa >= 5` e (`prosa/len >= 0.25` ou `prosa >= 20`) e (`cues_com_ingles/prosa >= 0.20`).
- CLI `validate` usa `pysubs2` quando disponível; fallback lê linhas de SRT (remove índice/tempo/tags) quando `pysubs2` não está instalado (testes de host).
- `select` imprime um único JSON e sai 0.

- [ ] **Step 4: Run test to verify it passes**

Run: `python3 translator/test-subtitle-source.py`
Expected: PASS (todos os casos).

- [ ] **Step 5: Commit**

```bash
git add translator/subtitle_source.py translator/test-subtitle-source.py
git commit -m "add subtitle source scoring and validation helper"
```

---

### Task 2: `translate-episode.sh` — seleção, rascunho, espaço, QA por fala e exit codes

**Files:**
- Modify: `scripts/translate-episode.sh`
- Test: `translator/test-translate-script.sh` (novo; usa `ffmpeg`/`ffprobe` do host e `TRADUZ_PY` dublê)
- Test: `translator/test-qa-fallback.py` (novo; testa o bloco de QA extraído/executável com fixtures SRT)

**Interfaces:**
- Consumes: `translator/subtitle_source.py` (Task 1).
- Produces:
  - Args novos: `--subtitle-file <path>`; `--track N` continua override manual; `--style` inalterado.
  - Env: `TRANSLATOR_SCRATCH_DIR` (default `/work`; cai para `${TMPDIR:-/tmp}` se ausente/ilegível), `QA_FORCE`, `QA_ABORT_PCT` (default 50), `QA_LIMITE_PCT` legado ignorado no novo portão.
  - Exit codes: `0` ok; `2` pulado terminal com stderr `PULADO:<reason>:<detalhe>` (`has_pt`, `no_translatable_subtitle`, `original_replaced`); `5` `NO_SPACE`; `6` `qa_systemic`; `7` `mux_failed`; `1` erro inesperado.
  - Saída de sucesso inclui linha `QA fallback_lines=<N>/<M>` (vazia/N=0 quando nenhum fallback).
- Limpeza: `trap` em `EXIT INT TERM HUP`; remove `$TMP`; remove `$DIR/.translate.tmp.mkv` e `$DIR/.translate.src.srt` enquanto `MV_DONE!=1`.

- [ ] **Step 1: Write the failing tests**

`translator/test-translate-script.sh`:
- Gera MKV pequeno com ffmpeg (2s, vídeo testsrc + 2 faixas de legenda: `Songs/Signs` com 8 cues curtas em maiúsculas e `Basic Subtitles` com 8 cues de prosa inglesa). Usa `TRADUZ_PY` apontando para um dublê Python que, quando chamado com `-`/stdin do script, devolve um SRT PT-BR previsível (lê `en.srt`/`en.ass` e grava `ptbr.srt` com texto prefixado `PT ` e o mesmo timing), e imprime `PROGRESSO`. O dublê precisa distinguir as duas invocações inline do script (tradução e QA) — detectar se o código stdin contém `pysubs2.load`/`ptbr.srt` e agir conforme; para o QA, executar o código real (ele não importa Argos).
- Caso A (seleção): executa `scripts/translate-episode.sh fixture.mkv` sem `--track` → exit 0; `ffprobe` mostra 3 faixas de legenda e a nova tem `title=PT-BR`, `language=por`; a fonte usada é `Basic Subtitles` (log contém `Basic Subtitles`).
- Caso B (`has_pt`): adiciona faixa `por` ao fixture e roda → exit 2, stderr contém `PULADO:has_pt`, MKV inalterado (hash antes/depois).
- Caso C (`no_translatable_subtitle`): fixture só com faixa `eng` de letreiros maiúsculos/curtos sem prosa → exit 2, stderr `PULADO:no_translatable_subtitle`.
- Caso D (espaço): `TRANSLATOR_SCRATCH_DIR` em tmp e `scripts/translate-episode.sh` com `ARQ` em diretório cujo `statvfs` é forçado por `TRANSLATE_TEST_FREE_BYTES` (env de teste lida no preflight do mux) → exit 5, stderr `NO_SPACE`, sem `.translate.tmp.mkv` órfão, hash inalterado.
- Caso E (`--subtitle-file`): passa um `.srt` externo inglês → exit 0, faixa injetada.
- Caso F (`original_replaced`): o dublê remove o MKV durante a tradução → exit 2, `PULADO:original_replaced`, sem `.translate.tmp.mkv`.
- Caso G (trap): inicia o script e envia SIGTERM durante a tradução (dublê segura por 2s) → exit diferente de 0, sem `.translate.tmp.mkv` e sem sobras em `$TRANSLATOR_SCRATCH_DIR`.

`translator/test-qa-fallback.py`:
- Injeta em `ptbr.srt` 10 falas: 1 falha isolada (linha vazia ou igual ao inglês) e 9 boas → QA substitui a falha pelo inglês original, mantém as 9 traduzidas, retorna exit 0 e imprime `fallback_lines=1/10`.
- 6 falhas de 10 (>50% e >=5) → exit 6 `qa_systemic` sem gravar `ptbr.srt` final; `QA_FORCE=1` → exit 0 com fallbacks.
- 0 falas traduzidas (10/10 fallback) → exit 6 mesmo com `QA_ABORT_PCT=100`.
- `QA_ABORT_PCT=70` com 6/10 falhas → passa (6 <= 70%).
- Letreiros/typeset fora do QA não contam como fallback.

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash translator/test-translate-script.sh; python3 translator/test-qa-fallback.py`
Expected: FAIL (script não aceita `--subtitle-file`, escolhe faixa errada, QA antigo aborta com rc=3, sem rc=5/6/7).

- [ ] **Step 3: Implement**

- Seleção: quando `TRACK` vazio e `SUBTITLE_FILE` vazio, chama `python3 "$HELPER" select --video "$ARQ" --ffprobe "${FFPROBE_BIN:-ffprobe}"`; `status=has_pt` → `echo "PULADO:has_pt: ..." >&2; exit 2`; `status=none` → `echo "PULADO:no_translatable_subtitle: <detail>" >&2; exit 2`; senão percorre `candidates`: para `embedded`, extrai `0:s:<rel>` para `$TMP/en.srt` (ou `.ass` com `--style`) e roda `python3 "$HELPER" validate --file "$TMP/en.srt"`; para `external`, valida direto o arquivo e copia/converte para `$TMP/en.srt` via ffmpeg; primeira válida vence. `--track`/`--subtitle-file` pulam a seleção automática (mas `--subtitle-file` ainda passa por `validate`? Não: override manual explícito; se `--style` presente extrai ASS).
- `TMP`: `SCRATCH="${TRANSLATOR_SCRATCH_DIR:-/work}"`; se não existir e não puder criar, usa `${TMPDIR:-/tmp}`; `TMP="$(mktemp -d "$SCRATCH/translate.XXXXXX")"`; `trap cleanup EXIT INT TERM HUP`.
- Preflight de mux: função `free_bytes <dir>` via `python3 -c 'os.statvfs'`; `size=$(stat -c %s "$ARQ")`; `required = int(size*1.05) + 100*1024*1024`; se livre < required → `echo NO_SPACE >&2; exit 5`. Antes do mux e antes de começar (se `TRANSLATE_TEST_FREE_BYTES` estiver setado, usa esse valor para o teste).
- QA por fala: substitui o bloco QA inline. Para cada cue de prosa (`PROSA`), valida a tradução (`ingles`, `negs`, `enc`, `ptpt`, `idn`, vazio); se falhar, troca `pt[i]` pelo texto inglês original (`en[i]`), incrementa `fallback_lines`. Grava `$D/pysubs2` ajustado em `$D/ptbr.qa.srt`; se `fallback_lines > 0` move para `$D/ptbr.srt`. Sistêmico: `traduzidas = len(PROSA) - fallback_lines`; aborta se `traduzidas == 0` ou (`fallback_lines > int(QA_ABORT_PCT/100*len(PROSA))` e `fallback_lines >= 5`), salvo `QA_FORCE`; imprime `fallback_lines=N/M` e sai 6. Senão imprime `fallback_lines=N/M` e continua.
- Exit codes: mux ffmpeg/verificação falhou → `echo "MUX_FAILED: ..." >&2; exit 7`; original sumiu → `PULADO:original_replaced: ...` exit 2; título `$NAME` já existe → `PULADO:has_pt: ...` exit 2.
- `resumo.txt`/saída do script: manter `PROGRESSO` e imprimir `QA fallback_lines=N/M`.

- [ ] **Step 4: Run tests to verify they pass**

Run: `bash translator/test-translate-script.sh && python3 translator/test-qa-fallback.py`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add scripts/translate-episode.sh translator/test-translate-script.sh translator/test-qa-fallback.py
git commit -m "select subtitle source and fallback per line in episode translation"
```

---

### Task 3: Fila SQLite persistente e worker no `translator/app.py`

**Files:**
- Modify: `translator/app.py`
- Test: `translator/test-queue.py` (novo)
- Test: `translator/test-ffprobe-env.py`, `translator/test-cues.py` (manter verdes)

**Interfaces:**
- Consumes: `translator/subtitle_source.py` (seleção leve para pré-checagem), saída do script (Task 2).
- Produces:
  - Env: `TRANSLATOR_STATE_DB` (default `/state/translator.db`), `TRANSLATOR_SCRATCH_DIR` (default `/work`), `TRANSLATOR_MEDIA_ROOT` (default `/animes`), `TRANSLATOR_ORPHAN_AGE_SECS` (default 21600), `TRANSLATOR_SCRATCH_AGE_SECS` (default 86400), `TRANSLATOR_POLL_SECS` (default 2).
  - Funções testáveis: `open_db(path=None)`, `enfileira(arq, dedup=False, now=None)`, `reivindica(conn, now=None)`, `finaliza(conn, arq, outcome, ...)`, `recupera_boot(conn)`, `limpa_orfaos(media_root, scratch, now, orphan_age, scratch_age)`, `preflight_espaco(arq, scratch, statvfs_fn=os.statvfs)`.
  - `traduzir(arq)` continua retornando string/estrutura compatível; passa a mapear rc 0/2/5/6/7/1 e timeout para outcome (`ok`, `skipped`, `deferred`, `failure` com reason).
  - Status publicados: `ok` (reason vazio ou `fallback_lines=N/M`), `skipped` (`has_pt`, `no_translatable_subtitle`, `original_replaced`), `deferred` (`no_space`, `retry_wait`), `failure` (`qa_systemic`, `timeout`, `mux_failed`, `unexpected`), `translating`.
- Schema:
  ```sql
  CREATE TABLE IF NOT EXISTS jobs (
    path TEXT PRIMARY KEY,
    fingerprint TEXT NOT NULL,
    status TEXT NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    attempts INTEGER NOT NULL DEFAULT 0,
    defer_count INTEGER NOT NULL DEFAULT 0,
    next_attempt_at REAL NOT NULL DEFAULT 0,
    priority INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    last_error TEXT NOT NULL DEFAULT ''
  );
  ```

- [ ] **Step 1: Write the failing tests**

`translator/test-queue.py` (stdlib `unittest`, `tempfile` DB, `mock.patch` em `disk_usage`/`traduzir`/`publica_status`):
- Boot recovery: linha `running` vira `queued`; `queued` permanece.
- Dedupe terminal: `done`, `skipped has_pt`, `skipped no_translatable_subtitle` com mesmo fingerprint não re-enfileiram (`enfileira` devolve False); fingerprint diferente reseta para `queued` com `attempts=0` e priority 0.
- `deferred`/`failed`: novo pedido reagenda `next_attempt_at=now`, `priority+1`, status `queued`, mantém `attempts` (failed) ou zera? — manter `attempts` e `defer_count`; só `no_space` usa `defer_count`.
- Prioridade: dois jobs due, o de maior `priority` sai primeiro; empate por `next_attempt_at` e `created_at`.
- Backoff `no_space`: `finaliza` com `deferred no_space` agenda now+900, depois now+3600, now+21600, now+43200 e repete 43200; não incrementa `attempts`.
- Backoff transitório: `qa_systemic`/`timeout`/`mux_failed`/`unexpected` incrementa `attempts`; após 1ª falha agenda now+60, após 2ª now+600, na 3ª publica `failure` e para; status `failed`.
- `retry_wait`: quando o job está `deferred` por `retry_wait` (transitório agendado) publica `deferred` com reason `retry_wait`? — publicar `deferred retry_wait` na primeira falha transitória agendada; na 3ª `failure`.
- Preflight: arquivo de 1 GiB com `statvfs` livre 500 MiB → `deferred no_space` sem chamar `traduzir`; livre 2 GiB mas scratch livre 100 MiB → `deferred no_space`; ambos suficientes → chama `traduzir`.
- Mapeamento de saída do script: rc 0 com `QA fallback_lines=2/10` → `ok`, reason `fallback_lines=2/10`; rc 2 `PULADO:has_pt: ...` → `skipped has_pt`; rc 2 `PULADO:no_translatable_subtitle: ...` → `skipped no_translatable_subtitle`; rc 2 `PULADO:original_replaced: ...` → `skipped original_replaced`; rc 5 → `deferred no_space`; rc 6 → `qa_systemic` (retry); rc 7 → `mux_failed` (retry); timeout → `timeout` (retry); exceção → `unexpected`.
- Duplicata em `queued`/`running` com `dedup=True` não duplica; `/translate` sem dedup em job running não cria segunda linha (mesma PK path).
- Órfãos: cria `.translate.tmp.mkv`/`.translate.src.srt` com mtime >6h e <6h em subárvore de `media_root`; só os antigos somem; rascunho `translate.*` >24h some, recente fica.
- `limpa_orfaos` não apaga arquivos de vídeo/legenda normais.
- `/health` com DB: `queue` reflete jobs `queued`+`running` (ou due); `/translate` 202 com `queue`.

- [ ] **Step 2: Run tests to verify they fail**

Run: `python3 translator/test-queue.py`
Expected: FAIL — funções/DB inexistentes (hoje `queue.Queue` e `_pendentes`).

- [ ] **Step 3: Implement**

- Remove `queue.Queue`/`_pendentes`; adiciona conexão SQLite (WAL, timeout 30s, `check_same_thread=False` com lock, ou conexão por operação com lock). `enfileira` faz upsert conforme regras e acorda o worker via `threading.Event`.
- Worker `processo_worker`: loop `reivindica` (marca `running`, atualiza `updated_at`), chama `preflight_espaco` antes do script; executa `traduzir(arq)` com progresso `translating` como hoje; aplica `finaliza`; publica status; `finally` garante que `running` não fica preso em exceção (marca falha/retry).
- `traduzir(arq)`: `Popen(["/bin/bash", SCRIPT, arq, "--name", NOME])` com env `TRANSLATOR_SCRATCH_DIR` herdado; lê stdout/stderr combinados; timeout 1800 → `timeout`; captura linhas `PROGRESSO`, `QA fallback_lines=`, `PULADO:`, `NO_SPACE`, `MUX_FAILED:`; retorna `Outcome(kind, reason, detail, fallback)`.
- `publica_status`: adiciona `deferred`/reasons; payload inalterado (campos de `events.json`).
- `preflight_espaco`: `required = int(size*1.05) + 100*1024*1024`; `statvfs(dir)` livre `f_bavail*f_frsize`; scratch mínimo 256 MiB; funções de leitura injetáveis para teste.
- `limpa_orfaos` no boot e antes de cada job; varre `media_root` com `os.walk`; remove `*.translate.tmp.mkv`/`*.translate.src.srt` com `mtime < now - age`; subpastas de `scratch` com `translate.` e mtime antigo.
- `recupera_boot`: `running` → `queued`; para arquivos que já têm faixa `PT-BR`/PT → `done`/`skipped has_pt` e publica se necessário.
- Handlers `/health`, `/stats`, `/translate`, `/events` passam a ler contagem do DB; mantém `/cues` intacto.
- Preserva `langs_subtitle` e `FFPROBE_BIN` (testes existentes).

- [ ] **Step 4: Run tests to verify they pass**

Run: `python3 translator/test-queue.py && python3 translator/test-cues.py && python3 translator/test-ffprobe-env.py && python3 translator/test-subtitle-source.py`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add translator/app.py translator/test-queue.py
git commit -m "persist translator queue with backoff and orphan cleanup"
```

---

### Task 4: Imagem, compose e configuração do translator

**Files:**
- Modify: `translator/Dockerfile`
- Modify: `docker-compose.translator.yml`
- Modify: `.env.example`
- Modify: `README.md`, `executor/README.md` (trechos do translator)
- Test: `translator/test-compose-config.sh` (novo; valida via `docker compose config` ou parser Python/yaml se disponível; fallback grep estrutural)

**Interfaces:**
- Consumes: `translator/subtitle_source.py` (Task 1), envs da Task 3.
- Produces: imagem com `/app/subtitle_source.py`; volumes nomeados `translator_state` (`/state`) e `translator_work` (`/work`); envs `TRANSLATOR_IMAGE` (default `translator:local`), `TRANSLATOR_STATE_DB`, `TRANSLATOR_SCRATCH_DIR`.

- [ ] **Step 1: Write the failing test**

`translator/test-compose-config.sh`:
- `docker compose -f docker-compose.translator.yml config` (com `MEDIA_DIR=/tmp/animes`, `TRANSLATOR_IMAGE=translator:trace-test`) sai 0 e mostra `image: translator:trace-test`, `pull_policy: missing`, volumes `/state` e `/work`, envs `TRANSLATOR_STATE_DB=/state/translator.db` e `TRANSLATOR_SCRATCH_DIR=/work`, alias `translator` na rede.
- `grep` no Dockerfile: copia `translator/subtitle_source.py` para `/app/subtitle_source.py`; cria `/state` e `/work`; `chmod` do helper/script.
- Sem IP fixo no compose (`grep -v '^#'` não contém `ipv4_address`).

- [ ] **Step 2: Run test to verify it fails**

Run: `bash translator/test-compose-config.sh`
Expected: FAIL (volumes/envs/helper ausentes).

- [ ] **Step 3: Implement**

- Dockerfile: `COPY translator/subtitle_source.py /app/subtitle_source.py`; `RUN mkdir -p /state /work && chown ${PUID}:${PGID} /state /work`; `ENV TRANSLATOR_STATE_DB=/state/translator.db TRANSLATOR_SCRATCH_DIR=/work`; `chmod 0755 /app/translate-episode.sh /app/subtitle_source.py` (somente leitura necessária para o helper; 0644 basta, use 0755 se CLI).
- Compose: adiciona envs, volumes `translator_state:/state`, `translator_work:/work`; top-level `volumes:` com os dois nomes; mantém `build`, `image`, `pull_policy: missing`, alias `translator`, `restart`.
- `.env.example`: documenta `TRANSLATOR_IMAGE=translator:local` (dev/local; a pipeline define `translator:trace-<run>`).
- Docs: README/executor README explicam volumes, estado e pipeline `translator-release`.

- [ ] **Step 4: Run test to verify it passes**

Run: `bash translator/test-compose-config.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add translator/Dockerfile docker-compose.translator.yml .env.example README.md executor/README.md translator/test-compose-config.sh
git commit -m "configure translator state and scratch volumes"
```

---

### Task 5: Deploy local, smoke `translator`, build com tag de run e sync do compose

**Files:**
- Modify: `executor/scripts/deploy.sh`
- Modify: `executor/scripts/pipeline-build.sh`
- Modify: `executor/scripts/pipeline-smoke-image.sh`
- Modify: `executor/scripts/pipeline-sync-stack.sh`
- Modify: `executor/scripts/pipeline-gates.sh`
- Create: `scripts/gate-translator.sh`
- Test: `executor/tests/deploy.test.sh`, `executor/tests/pipeline-build.test.sh`, `executor/tests/pipeline-smoke-image.test.sh`, `executor/tests/pipeline-sync-stack.test.sh`, `executor/tests/pipeline-gates.test.sh`

**Interfaces:**
- Consumes: compose do translator (Task 4).
- Produces:
  - `pipeline-build.sh`: `BUILD_TAG` com `{run_id}` é substituído pelo `RUN_ID` sanitizado (`[A-Za-z0-9_.-]`); sem placeholder mantém comportamento atual.
  - `deploy.sh`: quando o artefato ativo tem `published=false` e `local_image_id` válido, **não** executa `compose pull`; exporta `DEPLOY_ARTIFACT_ENV` com `artifact.ref`; identidade continua por `local_image_id`.
  - `pipeline-smoke-image.sh`: aceita artefato local (`published=false` + `local_image_id`) quando `PIPELINE_SMOKE_LOCAL_ARTIFACT=1`: não faz pull; confere `docker image inspect` id == `local_image_id`; usa `artifact.ref` como `REF`. Novo profile `translator`: porta 8080, `/health` `.status=="ok"`; sobe sidecar hub falso na mesma rede/namespace (python3 do container) gravando POSTs de `/ingest` em arquivo; gera fixture MKV com ffmpeg externo (2 faixas: letreiro e diálogo), copia para `/tmp/smoke-ep.mkv`, `POST /translate?path=/tmp/smoke-ep.mkv`, aguarda evento `status=ok` (timeout configurável `PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS` default 180), confere com `ffprobe` dentro do container que há faixa `por`/`PT-BR`, e que não sobrou `.translate.tmp.mkv`.
  - `pipeline-sync-stack.sh`: copia `docker-compose.translator.yml` para `STACK_DIR_FS`; `render_args` default inclui `translator-release`.
  - `pipeline-gates.sh`: se não há `scripts/gate.sh` mas há `scripts/gate-translator.sh`, roda `bash scripts/gate-translator.sh` no container de gates (mesma imagem/apt baseline).
  - `scripts/gate-translator.sh`: roda `python3 translator/test-subtitle-source.py`, `python3 translator/test-qa-fallback.py`, `python3 translator/test-queue.py`, `python3 translator/test-cues.py`, `python3 translator/test-ffprobe-env.py`, `bash translator/test-translate-script.sh`, `bash translator/test-compose-config.sh`, `bash executor/tests/translator-contract.test.sh`; falha no primeiro erro.

- [ ] **Step 1: Write the failing tests**

- `deploy.test.sh`: caso artefato local `{"published":false,"local_image_id":"sha256:...","ref":"translator:trace-42"}` com `DEPLOY_USE_ARTIFACT=1`/`DEPLOY_ARTIFACT_ENV=TRANSLATOR_IMAGE`: log de `docker` **não** contém `compose ... pull`; contém `up -d --no-deps translator`; identidade ok pelo id; caso publicado continua fazendo pull. Rollback em health red restaura imagem anterior e mantém a tag antiga.
- `pipeline-build.test.sh`: `BUILD_TAG="translator:trace-{run_id}"` com `EVENT_HUB_EVENT_ID=42` produz `docker build -t translator:trace-42`; tag com caractere inválido no run id → exit 64; sem placeholder comportamento inalterado.
- `pipeline-smoke-image.test.sh`: artefato local sem `PIPELINE_SMOKE_LOCAL_ARTIFACT=1` → exit 64; com `=1` e id divergente → fail `local_image`; profile `translator` com stubs (fake docker/ffmpeg/ffprobe/probe) sucesso e falha quando evento não chega `ok` ou faixa PT ausente.
- `pipeline-sync-stack.test.sh`: `docker-compose.translator.yml` do repo é copiado para o stack; render default inclui `translator-release`; teste existente de render args atualizado.
- `pipeline-gates.test.sh`: repo sem `scripts/gate.sh` e com `scripts/gate-translator.sh` executa o gate certo; repo com `scripts/gate.sh` continua igual.

- [ ] **Step 2: Run tests to verify they fail**

Run: `bash executor/tests/deploy.test.sh; bash executor/tests/pipeline-build.test.sh; bash executor/tests/pipeline-smoke-image.test.sh; bash executor/tests/pipeline-sync-stack.test.sh; bash executor/tests/pipeline-gates.test.sh`
Expected: FAIL nos casos novos (pull incondicional, sem placeholder, sem profile/artefato local, sem sync do compose, gates sem fallback).

- [ ] **Step 3: Implement**

- `pipeline-build.sh`: depois de resolver `RUN_ID`, se `BUILD_TAG` contém `{run_id}`, valida `RUN_ID` (`^[A-Za-z0-9_.-]+$` senão exit 64) e substitui; valida `BUILD_TAG` final.
- `deploy.sh`: variável `artifact_local=1` quando `artifact_expected_local_id` não vazio e `published=false`; condiciona `compose pull "$SERVICE"` a `artifact_local != 1` (e log `deploy: local artifact; skipping pull`); garante que `export_image_ref`/rollback usem o ref anterior para rollback (já existente).
- `pipeline-smoke-image.sh`: parse do artefato no início; branch local; profile `translator`; gera fixture via ffmpeg externo (mesmo `resolve_tool` do liveplay, reaproveitar helper); sidecar hub com `python3 -c` server que anexa cada POST a `/tmp/hub-events.jsonl`; `POST /translate` via probe (precisa suportar POST body? `container_probe_request` atual só GET; adicionar helper `container_probe_post` com `docker exec ... curl -sS -X POST`/python3 urllib ou usar `docker exec` direto com python3/curl); polling do arquivo via `docker exec cat`; verificação `ffprobe` via `docker exec`; cleanup do sidecar no trap.
- `pipeline-sync-stack.sh`: `cp "$src_root/repo/docker-compose.translator.yml" "$STACK_DIR_FS/docker-compose.translator.yml"`; `render_args` inclui `translator-release`.
- `pipeline-gates.sh`: no `sh -c` do container, escolher: `if [ -f scripts/gate.sh ]; then ... node scripts/gate.sh ...; elif [ -f scripts/gate-translator.sh ]; then bash scripts/gate-translator.sh; elif [ -f packages/player-ui/package.json ]; then ...` — manter o caminho atual para repos com `scripts/gate.sh` e o fallback liveplay existente.
- `scripts/gate-translator.sh`: `set -euo pipefail`, roda os testes listados, imprime `GATE: PASS` no fim.

- [ ] **Step 4: Run tests to verify they pass**

Run: os cinco testes acima + `bash scripts/gate-translator.sh` (se as dependências de host permitirem; os testes de script usam ffmpeg do host).
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add executor/scripts/deploy.sh executor/scripts/pipeline-build.sh executor/scripts/pipeline-smoke-image.sh executor/scripts/pipeline-sync-stack.sh executor/scripts/pipeline-gates.sh scripts/gate-translator.sh executor/tests/deploy.test.sh executor/tests/pipeline-build.test.sh executor/tests/pipeline-smoke-image.test.sh executor/tests/pipeline-sync-stack.test.sh executor/tests/pipeline-gates.test.sh
git commit -m "support local artifact deploy and translator smoke in pipelines"
```

---

### Task 6: Pipeline `translator-release` e testes de configuração

**Files:**
- Modify: `scripts/events.json`
- Modify: `scripts/tests/test_events_render.py`
- Test: `executor/tests/translator-contract.test.sh` (manter verde)

**Interfaces:**
- Consumes: scripts das Tasks 2–5.
- Produces: pipeline `translator-release` em `deploy.pipelines`:
  - `environments.release`: `REPO_URL=https://github.com/ravileal/media-server-stack.git`, `SOURCE_CHECKOUT=1`, `BUILD_CONTEXT=.`, `BUILD_DOCKERFILE=translator/Dockerfile`, `BUILD_TAG=translator:trace-{run_id}`, `PIPELINE_NAME=translator-release`, `PIPELINE_SMOKE_PROFILE=translator`, `PIPELINE_SMOKE_LOCAL_ARTIFACT=1`, `DEPLOY_USE_ARTIFACT=1`, `DEPLOY_SERVICE=translator`, `DEPLOY_ARTIFACT_ENV=TRANSLATOR_IMAGE`, `DEPLOY_ARTIFACT_ALLOW_LOCAL=1`, `DEPLOY_HEALTH_URL=http://translator:8080/health`, `DEPLOY_HEALTH_REQUIRE=status=ok`, `DEPLOY_HEALTH_RETRIES=20`, `DEPLOY_HEALTH_DELAY=2`, `PIPELINE_PRUNE_REFERENCE_CMD=docker inspect --format '{{.Config.Image}} {{.Image}}' $(docker ps -aq)`.
  - `default_environment: release`.
  - Inputs: `SOURCE_REF` (text, default `main`, opcional) ou nenhum input obrigatório; estágios: `checkout` (`pipeline-source-github`, docker false, env `REPO_URL`,`SOURCE_REF`,`SOURCE_CHECKOUT`,`GITHUB_TOKEN`,`PIPELINE_NAME`), `gates` (`pipeline-gates`, depends_on checkout, env `PIPELINE_NAME`,`GITHUB_TOKEN`,`PIPELINE_GATES_IMAGE`,`PIPELINE_GATES_GIT_IMAGE`,`PIPELINE_GATES_VOLUME`), `build` (`pipeline-build`, depends_on gates, env `BUILD_CONTEXT`,`BUILD_DOCKERFILE`,`BUILD_TAG`,`BUILD_ARGS`,`BUILD_LABELS`,`BUILD_VERSION`,`PIPELINE_NAME`,`GITHUB_TOKEN`), `smoke` (`pipeline-smoke-image`, depends_on build, env `PIPELINE_SMOKE_TAG`,`PIPELINE_SMOKE_CONTAINER_PORT`,`PIPELINE_SMOKE_BASE_URL`,`PIPELINE_SMOKE_RUN_ARGS`,`PIPELINE_SMOKE_PROFILE`,`PIPELINE_SMOKE_LOCAL_ARTIFACT`,`PIPELINE_SMOKE_WAIT_SECS`,`PIPELINE_SMOKE_POLL_INTERVAL`,`PIPELINE_SMOKE_HTTP_TIMEOUT`,`PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS`,`PIPELINE_SMOKE_FFMPEG`,`PIPELINE_SMOKE_FFPROBE`,`PIPELINE_NAME`,`PIPELINE_DOCKER`,`PIPELINE_CURL`), `deploy` (`deploy`, depends_on smoke, env igual ao deploy do `anideck-release`), `prune` (`pipeline-prune-images`, depends_on deploy, env igual ao prune do `anideck-release`).
  - Sem `publish`/`promote`/`tag` (imagem local; não vai para registry).
- `test_events_render.py`: adiciona `translator-release` aos slugs esperados (nova lista `LOCAL_DEPLOY_SLUGS` ou em `DEPLOY_SLUGS`), valida estágios, `BUILD_TAG` com `{run_id}`, envs de deploy/smoke, ausência de `PIPELINE_PUBLISH`/`GHCR_TOKEN`; contagem de tópicos continua 14.

- [ ] **Step 1: Write the failing tests**

Atualiza `scripts/tests/test_events_render.py` com asserções acima (pipeline existe, ordem dos estágios, envs, sem publish, render com `--deploy` continua 14 tópicos e slugs esperados).

- [ ] **Step 2: Run test to verify it fails**

Run: `python3 -m unittest scripts/tests/test_events_render.py`
Expected: FAIL — `translator-release` ausente.

- [ ] **Step 3: Implement**

- Adiciona o bloco `translator-release` em `scripts/events.json` dentro de `deploy.pipelines` (ex.: após `anideck-release`), seguindo a forma dos pipelines existentes e os envs acima.
- Ajusta `test_events_render.py` (slugs/asserções) e qualquer contagem fixa.
- `jq empty scripts/events.json` deve passar.

- [ ] **Step 4: Run test to verify it passes**

Run: `jq empty scripts/events.json && python3 -m unittest scripts/tests/test_events_render.py && bash executor/tests/translator-contract.test.sh`
Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add scripts/events.json scripts/tests/test_events_render.py
git commit -m "add translator-release pipeline with local build smoke and deploy"
```

---

### Task 7: Spec de domínio, docs finais, gate completo, reviewer e rollout

**Files:**
- Create: `/home/ravi/projects/specs/media-stack/translation.md` (fora do repo; commit no repo de specs se aplicável)
- Modify: `/home/ravi/projects/specs/media-stack/index.md` (domínio `translation` escrito; ajustar `download.md` se citar tradução como fora de escopo)
- Modify: `README.md`, `executor/README.md`, `TODO.md` (media-stack)
- Test: suíte completa do plano.

**Interfaces:**
- Consumes: Tasks 1–6.

- [ ] **Step 1: Escrever a spec de domínio**

`translation.md` com regras observáveis: seleção/ranking/validação (inclui `has_pt`/`no_translatable_subtitle`), QA por fala + sistêmico, espaço/rascunho/órfãos/retry, fila SQLite e status publicados, pipeline `translator-release` + rollback, e referências atuais (`translator/app.py`, `translator/subtitle_source.py`, `scripts/translate-episode.sh`, `scripts/events.json`, `executor/scripts/deploy.sh`). Atualizar `index.md` e `download.md`.

- [ ] **Step 2: Atualizar README/runbook do repo**

Documentar volumes `translator_state`/`translator_work`, status `deferred`/`skipped` reasons, pipeline `translator-release` (disparo manual, health, rollback) e que deploy é só via hub.

- [ ] **Step 3: Rodar todos os testes do plano e o gate do translator**

Run:
```bash
bash scripts/gate-translator.sh
python3 -m unittest scripts/tests/test_events_render.py
bash executor/tests/deploy.test.sh
bash executor/tests/pipeline-build.test.sh
bash executor/tests/pipeline-smoke-image.test.sh
bash executor/tests/pipeline-sync-stack.test.sh
bash executor/tests/pipeline-gates.test.sh
bash executor/tests/translator-contract.test.sh
```
Expected: todos PASS; `scripts/gate-translator.sh` imprime `GATE: PASS`.

- [ ] **Step 4: Atualizar `TODO.md` e commitar**

Marcar as tasks 1–7 como done com a prova medida (contagens/exit codes); `git add` explícito dos docs/TODO; commit `document translation queue statuses and release pipeline`.

- [ ] **Step 5: Reviewer separado read-only**

Despachar reviewer com spec + `git diff` do branch; veredito item a item por critério de aceite 1–4 e 7 citando `arquivo:linha`; "passou" sem número medido é FAIL. Corrigir achados e re-review.

- [ ] **Step 6: Entrega (somente com ok explícito do operador)**

Merge na `main` e push (a pipeline `media-stack` sincroniza compose/events; depois disparar `translator-release` via hub). Verificar em produção: imagem em execução = tag do run, `/health` ok, evento `subtitle.status ok` em episódio real, faixa PT-BR no MKV, próximo play em `ptbr/embedded`, nenhum `.translate.tmp.mkv` órfão, `docker compose config` convergente. Sem ok do operador, parar no commit local + relatório.
