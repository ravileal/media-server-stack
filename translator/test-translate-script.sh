#!/bin/bash
# test-translate-script.sh — integracao do scripts/translate-episode.sh com MKV real (ffmpeg).
#
# Usa ffmpeg/ffprobe do host e um TRADUZ_PY duble (sem Argos/ctranslate2).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
SCRIPT="$ROOT/scripts/translate-episode.sh"
FFMPEG=${FFMPEG_BIN:-ffmpeg}
FFPROBE=${FFPROBE_BIN:-ffprobe}

FAILS=0
CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
check() { # check <name> <cond...>
  local name="$1"; shift
  if "$@"; then ok "$name"; else fail "$name"; fi
}

[ -x "$SCRIPT" ] || { printf 'FAIL - script missing/not executable: %s\n' "$SCRIPT"; exit 1; }
command -v "$FFMPEG" >/dev/null || { printf 'FAIL - ffmpeg not found\n'; exit 1; }
command -v "$FFPROBE" >/dev/null || { printf 'FAIL - ffprobe not found\n'; exit 1; }

STATE=$(mktemp -d "${TMPDIR:-/tmp}/translate-script-test.XXXXXX")
cleanup() { rm -rf "$STATE"; }
trap cleanup EXIT

# --- duble TRADUZ_PY: distingue traducao (ctranslate2) de QA (executa o codigo real) ---
cat >"$STATE/trad.py" <<'PY'
#!/usr/bin/env python3
import os, re, sys, time

code = sys.stdin.read()
if "ctranslate2" in code:
    if os.environ.get("TRADUZ_TEST_REAL_LOOP"):
        if os.environ.get("TRADUZ_TEST_MARKER"):
            with open(os.environ["TRADUZ_TEST_MARKER"], "w") as fh:
                fh.write("started\n")
        import types
        cue_log = os.environ.get("TRADUZ_TEST_CUES_LOG")
        class _SP:
            def __init__(self, model_file=None):
                pass
            def encode(self, text, out_type=str):
                return ["<pt>"]
            def decode(self, tokens):
                return "Isso aqui não e apenas uma fala traduzida em portugues com calma"
        class _Hyp:
            def __init__(self):
                self.hypotheses = [["<pt>"]]
        class _Tr:
            def __init__(self, *args, **kwargs):
                pass
            def translate_batch(self, batch, beam_size=4):
                if cue_log:
                    with open(cue_log, "a") as fh:
                        fh.write("cue\n")
                return [_Hyp()]
        spm = types.ModuleType("sentencepiece")
        spm.SentencePieceProcessor = _SP
        ct2 = types.ModuleType("ctranslate2")
        ct2.Translator = _Tr
        sys.modules["sentencepiece"] = spm
        sys.modules["ctranslate2"] = ct2
        fake_home = os.environ.get("TRADUZ_TEST_FAKE_HOME")
        if fake_home:
            import pathlib
            pathlib.Path.home = classmethod(lambda cls: pathlib.Path(fake_home))
        g = {"__name__": "__main__", "__file__": "<real-loop>"}
        try:
            exec(compile(code, "<real-loop>", "exec"), g)
        except SystemExit as exc:
            sys.exit(exc.code)
        sys.exit(0)
    d = os.environ["TRADUZ_TMP"]
    if os.environ.get("TRADUZ_TEST_MARKER"):
        with open(os.environ["TRADUZ_TEST_MARKER"], "w") as fh:
            fh.write("started\n")
    if os.environ.get("TRADUZ_TEST_SLEEP"):
        time.sleep(float(os.environ["TRADUZ_TEST_SLEEP"]))
    if os.environ.get("TRADUZ_TEST_REMOVE"):
        try:
            os.remove(os.environ["TRADUZ_TEST_REMOVE"])
        except OSError:
            pass
    import pysubs2
    subs = pysubs2.load(os.path.join(d, "en.srt"), encoding="utf-8")
    evs = [e for e in subs if e.type == "Dialogue"]
    total = max(1, len(evs))
    for i, e in enumerate(evs, 1):
        e.text = f"PT fala traduzida numero {i} com bastante texto"
        if i % max(1, total // 4) == 0 or i == total:
            print(f"PROGRESSO {i}/{total}", flush=True)
    subs.save(os.path.join(d, "ptbr.srt"), encoding="utf-8", format_="srt")
    with open(os.path.join(d, "resumo.txt"), "w") as fh:
        fh.write(f"{len(evs)} 0 0 0.1\n")
else:
    g = {"__name__": "__main__", "__file__": "<qa>"}
    try:
        exec(compile(code, "<qa>", "exec"), g)
    except SystemExit as exc:
        sys.exit(exc.code)
PY
chmod +x "$STATE/trad.py"

# --- geradores de SRT ---
make_prose_srt() { # <out> <n>
  local out="$1" n="$2" i
  : >"$out"
  local texts=(
    "I can't believe you did that to me."
    "What are you talking about right now?"
    "We have to leave before they find us."
    "You don't understand how dangerous this is."
    "The door is locked and nobody has the key."
    "She said that she would come back tomorrow."
    "Are you sure this is the right place?"
    "They told me not to trust anyone here."
    "This is not what I expected at all."
    "Do you want me to call him for you?"
  )
  for ((i = 1; i <= n; i++)); do
    local t="${texts[$(( (i - 1) % 10 ))]}"
    local s=$(( i - 1 ))
    printf '%d\n00:00:%02d,000 --> 00:00:%02d,500\n%s\n\n' "$i" "$s" "$s" "$t" >>"$out"
  done
}

make_signs_srt() { # <out> <n>
  local out="$1" n="$2" i
  : >"$out"
  local texts=(RYUUKI TENKAICHI SAIYAN "CAPSULE CORP" "KAME HOUSE" TOURNAMENT SAGA "NEXT TIME")
  for ((i = 1; i <= n; i++)); do
    local t="${texts[$(( (i - 1) % 8 ))]}"
    local s=$(( i - 1 ))
    printf '%d\n00:00:%02d,000 --> 00:00:%02d,500\n%s\n\n' "$i" "$s" "$s" "$t" >>"$out"
  done
}

make_fixture() { # <out.mkv> <mode: basic|songs|with_pt>
  local out="$1" mode="$2" tmp
  tmp=$(mktemp -d "$STATE/fx.XXXXXX")
  "$FFMPEG" -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc=size=160x120:rate=10:duration=9" \
    -c:v libx264 -preset ultrafast -pix_fmt yuv420p "$tmp/video.mkv" || return 1
  make_signs_srt "$tmp/signs.srt" 8
  make_prose_srt "$tmp/basic.srt" 8
  local args=(-hide_banner -loglevel error -y -i "$tmp/video.mkv")
  case "$mode" in
    basic)
      args+=(-i "$tmp/signs.srt" -i "$tmp/basic.srt"
        -map 0 -map 1 -map 2 -c copy
        -metadata:s:s:0 language=eng -metadata:s:s:0 title="Songs/Signs/NEPs"
        -metadata:s:s:1 language=eng -metadata:s:s:1 title="Basic Subtitles")
      ;;
    songs)
      args+=(-i "$tmp/signs.srt"
        -map 0 -map 1 -c copy
        -metadata:s:s:0 language=eng -metadata:s:s:0 title="Songs/Signs/NEPs")
      ;;
    with_pt)
      make_prose_srt "$tmp/pt.srt" 4
      args+=(-i "$tmp/signs.srt" -i "$tmp/basic.srt" -i "$tmp/pt.srt"
        -map 0 -map 1 -map 2 -map 3 -c copy
        -metadata:s:s:0 language=eng -metadata:s:s:0 title="Songs/Signs/NEPs"
        -metadata:s:s:1 language=eng -metadata:s:s:1 title="Basic Subtitles"
        -metadata:s:s:2 language=por -metadata:s:s:2 title="Legenda PT-BR")
      ;;
  esac
  args+=("$out")
  "$FFMPEG" "${args[@]}"
}

sub_tracks() { # <mkv> -> lines "language|title"
  "$FFPROBE" -v error -select_streams s -show_entries stream_tags=language,title -of csv=p=0 "$1"
}
sha_of() { sha256sum "$1" | awk '{print $1}'; }

run_script() { # run_script <out> <err> <env...> -- <args...>
  local out="$1" err="$2"; shift 2
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "$#" -gt 0 ] && shift
  /usr/bin/env -u TRANSLATE_TEST_FREE_BYTES -u TRADUZ_TEST_SLEEP -u TRADUZ_TEST_REMOVE \
    -u TRADUZ_TEST_MARKER -u QA_FORCE -u QA_ABORT_PCT \
    "${envs[@]}" bash "$SCRIPT" "$@" >"$out" 2>"$err"
}

# ================= Caso A: selecao automatica escolhe Basic Subtitles =================
A_DIR="$STATE/caseA"; mkdir -p "$A_DIR"
make_fixture "$A_DIR/ep.mkv" basic
SCRATCH_A="$STATE/scratchA"; mkdir -p "$SCRATCH_A"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/a.out" "$STATE/a.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_A" -- "$A_DIR/ep.mkv"
RC=$?
check "A: exit 0" test "$RC" -eq 0
grep -q "Basic Subtitles" "$STATE/a.out" "$STATE/a.err" \
  && ok "A: log cita Basic Subtitles" || fail "A: log nao cita Basic Subtitles"
NSUB=$("$FFPROBE" -v error -select_streams s -show_entries stream=index -of csv=p=0 "$A_DIR/ep.mkv" | wc -l)
check "A: 3 faixas de legenda" test "$NSUB" -eq 3
TRACKS=$(sub_tracks "$A_DIR/ep.mkv")
printf '%s\n' "$TRACKS" | grep -q "por,PT-BR" \
  && ok "A: nova faixa por/PT-BR" || fail "A: nova faixa ausente ($TRACKS)"
grep -q "QA fallback_lines=" "$STATE/a.out" \
  && ok "A: saida tem QA fallback_lines" || fail "A: saida sem QA fallback_lines"
if [ -z "$(ls -A "$SCRATCH_A" 2>/dev/null)" ]; then
  ok "A: rascunho limpo"
else
  fail "A: sobras no rascunho: $(ls -A "$SCRATCH_A")"
fi

# ================= Caso B: has_pt (ja existe faixa por) =================
B_DIR="$STATE/caseB"; mkdir -p "$B_DIR"
make_fixture "$B_DIR/ep.mkv" with_pt
HASH_B=$(sha_of "$B_DIR/ep.mkv")
SCRATCH_B="$STATE/scratchB"; mkdir -p "$SCRATCH_B"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/b.out" "$STATE/b.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_B" -- "$B_DIR/ep.mkv"
RC=$?
check "B: exit 2" test "$RC" -eq 2
grep -q "PULADO:has_pt" "$STATE/b.err" \
  && ok "B: stderr PULADO:has_pt" || fail "B: stderr sem PULADO:has_pt ($(cat "$STATE/b.err"))"
check "B: MKV inalterado" test "$(sha_of "$B_DIR/ep.mkv")" = "$HASH_B"

# ================= Caso C: no_translatable_subtitle (so letreiros) =================
C_DIR="$STATE/caseC"; mkdir -p "$C_DIR"
make_fixture "$C_DIR/ep.mkv" songs
HASH_C=$(sha_of "$C_DIR/ep.mkv")
SCRATCH_C="$STATE/scratchC"; mkdir -p "$SCRATCH_C"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/c.out" "$STATE/c.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_C" -- "$C_DIR/ep.mkv"
RC=$?
check "C: exit 2" test "$RC" -eq 2
grep -q "PULADO:no_translatable_subtitle" "$STATE/c.err" \
  && ok "C: stderr PULADO:no_translatable_subtitle" || fail "C: stderr sem PULADO:no_translatable_subtitle ($(cat "$STATE/c.err"))"
check "C: MKV inalterado" test "$(sha_of "$C_DIR/ep.mkv")" = "$HASH_C"

# ================= Caso D: sem espaco =================
D_DIR="$STATE/caseD"; mkdir -p "$D_DIR"
make_fixture "$D_DIR/ep.mkv" basic
HASH_D=$(sha_of "$D_DIR/ep.mkv")
SCRATCH_D="$STATE/scratchD"; mkdir -p "$SCRATCH_D"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/d.out" "$STATE/d.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_D" TRANSLATE_TEST_FREE_BYTES=1024 -- "$D_DIR/ep.mkv"
RC=$?
check "D: exit 5" test "$RC" -eq 5
grep -q "NO_SPACE" "$STATE/d.err" \
  && ok "D: stderr NO_SPACE" || fail "D: stderr sem NO_SPACE ($(cat "$STATE/d.err"))"
check "D: MKV inalterado" test "$(sha_of "$D_DIR/ep.mkv")" = "$HASH_D"
check "D: sem .translate.tmp.mkv" test ! -e "$D_DIR/.translate.tmp.mkv"

# ================= Caso E: --subtitle-file =================
E_DIR="$STATE/caseE"; mkdir -p "$E_DIR"
make_fixture "$E_DIR/ep.mkv" songs
make_prose_srt "$E_DIR/external.en.srt" 8
SCRATCH_E="$STATE/scratchE"; mkdir -p "$SCRATCH_E"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/e.out" "$STATE/e.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_E" -- "$E_DIR/ep.mkv" --subtitle-file "$E_DIR/external.en.srt"
RC=$?
check "E: exit 0" test "$RC" -eq 0
NSUB=$("$FFPROBE" -v error -select_streams s -show_entries stream=index -of csv=p=0 "$E_DIR/ep.mkv" | wc -l)
check "E: faixa injetada (2 faixas)" test "$NSUB" -eq 2
sub_tracks "$E_DIR/ep.mkv" | grep -q "por,PT-BR" \
  && ok "E: nova faixa por/PT-BR" || fail "E: nova faixa ausente"

# ================= Caso F: original_replaced =================
F_DIR="$STATE/caseF"; mkdir -p "$F_DIR"
make_fixture "$F_DIR/ep.mkv" basic
SCRATCH_F="$STATE/scratchF"; mkdir -p "$SCRATCH_F"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/f.out" "$STATE/f.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_F" TRADUZ_TEST_REMOVE="$F_DIR/ep.mkv" -- "$F_DIR/ep.mkv"
RC=$?
check "F: exit 2" test "$RC" -eq 2
grep -q "PULADO:original_replaced" "$STATE/f.err" \
  && ok "F: stderr PULADO:original_replaced" || fail "F: stderr sem PULADO:original_replaced ($(cat "$STATE/f.err"))"
check "F: sem .translate.tmp.mkv" test ! -e "$F_DIR/.translate.tmp.mkv"
check "F: original nao recriado" test ! -e "$F_DIR/ep.mkv"

# ================= Caso G: trap SIGTERM =================
G_DIR="$STATE/caseG"; mkdir -p "$G_DIR"
make_fixture "$G_DIR/ep.mkv" basic
HASH_G=$(sha_of "$G_DIR/ep.mkv")
SCRATCH_G="$STATE/scratchG"; mkdir -p "$SCRATCH_G"
MARKER_G="$STATE/g.marker"
/usr/bin/env -u TRANSLATE_TEST_FREE_BYTES -u QA_FORCE -u QA_ABORT_PCT \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_G" TRADUZ_PY="$STATE/trad.py" \
  TRADUZ_TEST_SLEEP=5 TRADUZ_TEST_MARKER="$MARKER_G" \
  bash "$SCRIPT" "$G_DIR/ep.mkv" >"$STATE/g.out" 2>"$STATE/g.err" &
PID=$!
for _ in $(seq 1 100); do
  [ -f "$MARKER_G" ] && break
  sleep 0.1
done
if [ -f "$MARKER_G" ]; then
  ok "G: traducao iniciou"
else
  fail "G: traducao nao iniciou"
fi
kill -TERM "$PID" 2>/dev/null || true
wait "$PID"; RC=$?
if [ "$RC" -ne 0 ]; then ok "G: exit diferente de 0 (rc=$RC)"; else fail "G: exit 0 apos SIGTERM"; fi
check "G: MKV inalterado" test "$(sha_of "$G_DIR/ep.mkv")" = "$HASH_G"
check "G: sem .translate.tmp.mkv" test ! -e "$G_DIR/.translate.tmp.mkv"
if [ -z "$(ls -A "$SCRATCH_G" 2>/dev/null)" ]; then
  ok "G: rascunho limpo"
else
  fail "G: sobras no rascunho: $(ls -A "$SCRATCH_G")"
fi

# ================= Caso H: loop real pausa enquanto flag live esta' fresca =================
H_DIR="$STATE/caseH"; mkdir -p "$H_DIR"
make_fixture "$H_DIR/ep.mkv" basic
SCRATCH_H="$STATE/scratchH"; mkdir -p "$SCRATCH_H"
FLAG_H="$SCRATCH_H/.live-active"
CUE_LOG_H="$STATE/h.cues"
STARTED_H="$STATE/h.started"
FAKE_HOME="$STATE/fakehome"
mkdir -p "$FAKE_HOME/.local/share/argos-translate/packages/translate-en_pb-1_9/model"
: > "$FAKE_HOME/.local/share/argos-translate/packages/translate-en_pb-1_9/sentencepiece.model"
: > "$FLAG_H"
TRADUZ_PY="$STATE/trad.py" run_script "$STATE/h.out" "$STATE/h.err" \
  TRANSLATOR_SCRATCH_DIR="$SCRATCH_H" TRANSLATOR_LIVE_FLAG="$FLAG_H" \
  TRADUZ_TEST_FAKE_HOME="$FAKE_HOME" \
  TRADUZ_TEST_REAL_LOOP=1 TRADUZ_TEST_CUES_LOG="$CUE_LOG_H" TRADUZ_TEST_MARKER="$STARTED_H" \
  -- "$H_DIR/ep.mkv" &
PID_H=$!
for _ in $(seq 1 100); do
  [ -f "$STARTED_H" ] && break
  sleep 0.1
done
if [ -f "$STARTED_H" ]; then
  ok "H: loop real iniciou"
else
  fail "H: loop real nao iniciou"
fi
sleep 0.3
if [ ! -s "$CUE_LOG_H" ]; then
  ok "H: loop real pausou antes do cue com flag live fresca"
else
  fail "H: loop real traduziu com flag live ativa ($(cat "$CUE_LOG_H" 2>/dev/null))"
fi
rm -f "$FLAG_H"
wait "$PID_H"; RC_H=$?
check "H: exit 0 apos remover a flag" test "$RC_H" -eq 0
if [ -s "$CUE_LOG_H" ]; then
  ok "H: loop real retomou depois da flag removida"
else
  fail "H: loop real nao traduziu apos remover a flag ($(cat "$STATE/h.err" 2>/dev/null))"
fi
sub_tracks "$H_DIR/ep.mkv" | grep -q "por,PT-BR" \
  && ok "H: faixa PT-BR injetada" || fail "H: faixa PT-BR ausente"

echo
if [ "$FAILS" -ne 0 ]; then
  echo "FALHOU: $FAILS/$CHECKS checks falharam"
  exit 1
fi
echo "OK: $CHECKS/$CHECKS checks passaram"
exit 0
