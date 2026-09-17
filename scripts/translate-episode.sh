#!/usr/bin/env bash
# translate-episode.sh - translate a subtitle embutida de um video e injeta a faixa traduzida NO PROPRIO ARQUIVO.
#
#   uso:  translate-episode.sh <file.mkv> [--name "PT-BR"] [--track N] [--backup] [--verify]
#
# Estrategia: Argos Translate (pacote en->pb = portugues do BRASIL) + normalizador de regras PT-PT->PT-BR.
# Sem LLM, sem GPU, sem dicionario de obra -> generaliza para qualquer episode.
#
# Requisitos: ffmpeg/ffprobe + python com ctranslate2/sentencepiece/pysubs2 + pacote Argos en->pb.
# Sem docker, sem mkvmerge (aposentado 13/09/2026).
set -euo pipefail

VENV="${TRADUZ_VENV:-/mnt/hdd_storage/e2e-subtest/.argos-venv}"
ARQ=""; NOME="PT-BR"; TRACK=""; BACKUP=0; VERIFICAR=0

while [ $# -gt 0 ]; do
  case "$1" in
    --name) NOME="$2"; shift 2;;
    --track) TRACK="$2"; shift 2;;
    --backup) BACKUP=1; shift;;
    --verify) VERIFICAR=1; shift;;
    -h|--help) sed -n '2,10p' "$0"; exit 0;;
    *) ARQ="$1"; shift;;
  esac
done
[ -n "$ARQ" ] && [ -f "$ARQ" ] || { echo "uso: $0 <file.mkv> [--name \"PT-BR\"] [--track N] [--backup] [--verify]" >&2; exit 1; }

DIR="$(cd "$(dirname "$ARQ")" && pwd)"; BASE="$(basename "$ARQ")"
TMP="$(mktemp -d)"
# MV_DONE=1 so depois de o tmp do mux virar o file final: garante que uma saida no meio
# (ex.: o Sonarr substituiu o file e o ffprobe do DUR_A falhou) nao deixe .translate.tmp.mkv orfao.
MV_DONE=0
trap 'rm -rf "$TMP"; [ "$MV_DONE" = "1" ] || rm -f "$DIR/.translate.tmp.mkv"' EXIT
T0=$(date +%s)

# ---------- 1. escolher/extrair a trilha de subtitle (inglesa de preferencia) ----------
if [ -n "$TRACK" ]; then REL="$TRACK"; else
  # candidatos: "index,idioma,titulo" de cada trilha de subtitle
  CAND="$(ffprobe -v error -select_streams s -show_entries stream=index:stream_tags=language,title -of csv=p=0 "$ARQ")"
  # regra geral p/ releases com varias trilhas: preferir a de DIALOGO COMPLETO
  # (titulo com Full/Caption/Complete/Dialogue); senao a 1a inglesa; senao a 1a subtitle
  ALVO="$(printf '%s\n' "$CAND" | awk -F, '$2=="eng" && tolower($3) ~ /full|caption|complete|dialogue/ {print $1; exit}')"
  [ -n "$ALVO" ] || ALVO="$(printf '%s\n' "$CAND" | awk -F, '$2=="eng"{print $1; exit}')"
  [ -n "$ALVO" ] || ALVO="$(printf '%s\n' "$CAND" | head -1 | cut -d, -f1)"
  [ -n "$ALVO" ] || { echo "error: nao ha trilha de subtitle em $BASE" >&2; exit 1; }
  REL="$(printf '%s\n' "$CAND" | awk -F, -v a="$ALVO" '{n++; if ($1==a) print n-1}')"
fi
TITULO_SRC="$(printf '%s\n' "${CAND:-$(ffprobe -v error -select_streams s:$REL -show_entries stream_tags=title -of csv=p=0 "$ARQ")}" | awk -F, -v a="${ALVO:-}" '$1==a{print $3}')"
LANG_SRC="$(ffprobe -v error -select_streams s:$REL -show_entries stream_tags=language -of csv=p=0 "$ARQ" | head -1)"
ffprobe -v error -select_streams s -show_entries stream=index:stream_tags=language,title -of csv=p=0 "$ARQ" > "$TMP/antes.txt"
N_SUBS_ANTES=$(wc -l < "$TMP/antes.txt")
echo "== input : $BASE (subtitles antes: $N_SUBS_ANTES)"
echo "== fonte   : subtitle s:$REL (idioma '${LANG_SRC:-?}'${TITULO_SRC:+, titulo '$TITULO_SRC'})  |  new faixa: '$NOME'"

T=$(date +%s)
ffmpeg -y -loglevel error -i "$ARQ" -map "0:s:$REL" "$TMP/en.srt"
echo "== [1/4] extracao                     : $(($(date +%s)-T))s"

# ---------- 2. traduzir (Argos pb) + normalizar PT-PT->PT-BR, mantendo os tempos ----------
T=$(date +%s)
TRADUZ_TMP="$TMP" "${TRADUZ_PY:-$VENV/bin/python}" - <<'PY'
import os, re, time, glob, pathlib
import ctranslate2, sentencepiece as spm, pysubs2
D = os.environ["TRADUZ_TMP"]; t0 = time.time()

# --- motor Argos sem stanza/torch: ctranslate2 + sentencepiece direto (mesmos parametros do Argos) ---
_pkgs = glob.glob(str(pathlib.Path.home() / ".local/share/argos-translate/packages/translate-en_pb-*"))
if not _pkgs:
    raise SystemExit("error: pacote Argos en->pb nao found (instale com argospm/argostranslate)")
PKG = pathlib.Path(sorted(_pkgs)[-1])
_sp = spm.SentencePieceProcessor(model_file=str(PKG / "sentencepiece.model"))
_tr = ctranslate2.Translator(str(PKG / "model"), device="cpu", inter_threads=1, intra_threads=0,
                             compute_type="auto")

def translate_line(t):
    """Equivale a argostranslate.translate.translate(t, 'en', 'pb'): beam 4, ct2 cpu/int8, sem split de frases."""
    h = _tr.translate_batch([_sp.encode(t, out_type=str)], beam_size=4)[0].hypotheses[0]
    return re.sub(r"\s+", " ", _sp.decode(h).replace("\u2581", " ")).strip()

ABREV = re.compile(r"\b(Mr|Mrs|Ms|Dr|Prof|St|vs|etc|Jr|Sr|no|No|Inc|Ltd)\.$")
def translate_trecho(t):
    """Translate por FRASE e remonta o bloco. O modelo en->pb as vezes engole o fim de
    um bloco com varias frases ("Don't fight him? But he's tricking me." -> so
    "Mas ele esta me enganando."); fatiar por frase devolve o bloco inteiro.
    Abreviacoes (Mr. Smith) nao quebram."""
    partes = [p for p in re.split(r"(?<=[.!?\u2026])\s+(?=[A-Z\u00c1\u00c9\u00cd\u00d3\u00da\u00c2\u00ca\u00d4\u00c3\u00d5\"'\u201c])", t) if p.strip()]
    juntas = []
    for p in partes:
        if juntas and ABREV.search(juntas[-1].strip()):
            juntas[-1] = juntas[-1] + " " + p
        else:
            juntas.append(p)
    if len(juntas) <= 1:
        return translate_line(t)
    return " ".join(translate_line(p).strip() for p in juntas).strip()

LEX = {"telemóvel":"celular","casa de banho":"banheiro","autocarro":"ônibus","pequeno-almoço":"café da manhã",
       "ecrã":"tela","utilizador":"usuário","rapariga":"garota","frigorífico":"geladeira","autoclismo":"descarga",
       "comboio":"trem","sumo":"suco","connosco":"conosco","convosco":"com vocês","contigo":"com você",
       "equipa":"equipe","facto":"fato","objectivo":"objetivo","acção":"ação","a seguir":"depois"}
VERBOS = {"tens":"tem","estás":"está","estas":"está","queres":"quer","podes":"pode","vais":"vai","fazes":"faz",
          "achas":"acha","sabes":"sabe","és":"é","dizes":"diz","pensas":"pensa","foste":"foi","serás":"será",
          "conseguiste":"conseguiu","querias":"queria","deverias":"deveria","terias":"teria","havias":"havia"}
AUX = {"estou":"estou","está":"está","estás":"você está","estamos":"estamos","estão":"estão"}
GER = {"ar":"ando","er":"endo","ir":"indo"}

def normaliza(t):
    s = t
    for k, v in LEX.items():
        s = re.sub(r"\b" + re.escape(k) + r"\b", v, s, flags=re.I)
    s = re.sub(r"\b(estou|está|estás|estamos|estão)\s+a\s+(\w+?)(ar|er|ir)\b",
               lambda m: AUX.get(m.group(1).lower(), m.group(1).lower()) + " " + m.group(2).lower()
               + GER.get(m.group(3).lower(), ""), s, flags=re.I)
    s = re.sub(r"\b(preciso|precisamos|tenho|temos|tinha|tínhamos|vou|vamos|há)\s+de\s+(?=\w)", r"\1 ", s, flags=re.I)
    for a, b in (("a minha","minha"),("o meu","meu"),("a tua","sua"),("o teu","seu"),("a vossa","sua"),("o vosso","seu"),
                 ("as minhas","minhas"),("os meus","meus"),("as tuas","suas"),("os teus","seus")):
        s = re.sub(r"\b" + a + r"\b", b, s, flags=re.I)
    s = re.sub(r"\bti\b", "você", s, flags=re.I)
    for k, v in VERBOS.items():
        s = re.sub(r"\b" + k + r"\b", v, s, flags=re.I)
    s = re.sub(r"\btu\b", "você", s, flags=re.I)
    return re.sub(r"\bvós\b", "vocês", s, flags=re.I)

def caixa_alta(t):
    L = [c for c in t if c.isalpha()]
    return bool(L) and sum(1 for c in L if c.isupper()) / len(L) > 0.85

def limpa_texto(t):
    """Tira estilo antes de traduzir: override de ASS ({\\i1}, {\\pos(...)}), tags
    HTML/fonte (<font ...>, <b>, <br>) e entidades (&nbsp;). Nao e cosmetico:
    release com typeset traz <font ...> NO TEXTO e a tag vaza pra translation
    (a fala vira 'Rudeus Greyrat' / 'D i a ry' - visto no [MTBB] em 14/09/2026)."""
    t = re.sub(r"\{[^}]*\}", " ", t)                                        # override de ASS
    t = re.sub(r"</?[A-Za-z][A-Za-z0-9]*(?:\s[^<>]{0,120})?/?>", " ", t)    # <font ...>, <b>, <br/>
    t = re.sub(r"&[A-Za-z]{2,8};|&#\d{2,5};", " ", t)                       # &nbsp; &amp; &#160;
    t = t.replace(chr(92) + "N", " ").replace(chr(92) + "n", " ")            # quebra de line
    t = t.replace(chr(92) + "h", " ")                                        # hard space
    return re.sub(r"\s+", " ", t.replace("\n", " ")).strip()

subs = pysubs2.load(f"{D}/en.srt", encoding="utf-8")
evs = [e for e in subs if e.type == "Dialogue"]
en = [limpa_texto(e.text) for e in evs]
pt, cards, vazias = [], 0, 0
for txt in en:
    if not txt:
        pt.append(""); continue
    caps = caixa_alta(txt)
    src = " ".join(w.capitalize() if (len(w) > 3 and w.isupper()) else w for w in txt.split()) if caps else txt
    out = normaliza(translate_trecho(src))
    if caps:
        out, cards = out.upper(), cards + 1
    if not out:
        vazias += 1
    pt.append(out)
for e, t in zip(evs, pt):
    if t:
        e.text = t
subs.save(f"{D}/ptbr.srt", encoding="utf-8", format_="srt")
with open(f"{D}/resumo.txt", "w") as fh:
    fh.write(f"{len(evs)} {cards} {vazias} {time.time()-t0:.1f}\n")
PY
read -r N_EV N_CARDS N_VAZ S_TRAD < "$TMP/resumo.txt"
echo "== [2/4] Argos pb + normalizacao        : $(($(date +%s)-T))s ($N_EV blocos, $N_VAZ vazios, $N_CARDS cards)"

# ---------- 3. checagem line-a-line contra o ingles (porteiro) ----------
T=$(date +%s)
TRADUZ_TMP="$TMP" "${TRADUZ_PY:-$VENV/bin/python}" - <<'PY'
import os, re, sys
import pysubs2
D = os.environ["TRADUZ_TMP"]
def ev(p): return [e for e in pysubs2.load(p, encoding="utf-8") if e.type == "Dialogue"]
def _limpa(t):
    t = re.sub(r"\{[^}]*\}", " ", t)
    t = re.sub(r"</?[A-Za-z][A-Za-z0-9]*(?:\s[^<>]{0,120})?/?>", " ", t)
    t = re.sub(r"&[A-Za-z]{2,8};|&#\d{2,5};", " ", t)
    t = t.replace(chr(92) + "N", " ").replace(chr(92) + "n", " ").replace(chr(92) + "h", " ")
    return re.sub(r"\s+", " ", t.replace("\n", " ")).strip()

def prosa(t):
    """So DIALOGO conta pro QA. Letreiro/typeset/placa/musica ficam fora: releases
    como [MTBB] repetem placas de name e cartelas que o Argos devolve iguais, e elas
    derrubavam o portao (796 defeitos) com o dialogo traduzido corretamente."""
    if not t:
        return False
    letras = [c for c in t if c.isalpha()]
    if len(letras) < 6 or len(t) < 12 or len(t.split()) < 3:
        return False
    if sum(1 for c in letras if c.isupper()) / len(letras) > 0.8:
        return False
    return True

en = [_limpa(e.text) for e in ev(f"{D}/en.srt")]
pt = [_limpa(e.text) for e in ev(f"{D}/ptbr.srt")]
EN_SO = re.compile(r"\b(the|and|you|your|what|are|is|don't|it's|with|from|they|hey|yeah|okay)\b", re.I)
EN_NEG = re.compile(r"\b(not|no|don't|doesn't|didn't|can't|won't|never|nothing|nobody)\b", re.I)
PT_NEG = re.compile(r"\b(n[ãa]o|nunca|jamais|sem|nem|nada|nenhum|nenhuma|ningu[ée]m|tampouco)\b", re.I)
PT_PT = re.compile(r"\b(queres|est[áa]s|tens|podes|vais|fazes|achas|sabes|preciso de|estou a|contigo|connosco|a minha|o meu|equipa)\b", re.I)
# names proprios / cards curtos nao contam como "nao traduzida"
def name(t): return len(t.split()) <= 3 and all(w[:1].isupper() or w.isupper() for w in t.split() if w)
PROSA = [i for i, a in enumerate(en) if prosa(a)]
ingles = [i for i in PROSA if i < len(pt) and EN_SO.search(pt[i])]
negs = [i for i in PROSA if i < len(pt) and EN_NEG.search(en[i]) and pt[i] and not PT_NEG.search(pt[i])]
enc = [i for i in PROSA if i < len(pt) and pt[i] and len(pt[i]) < 0.45 * len(en[i])]
ptpt = [i for i in PROSA if i < len(pt) and PT_PT.search(pt[i])]
idn = [i for i in PROSA if i < len(pt) and en[i].strip().lower() == pt[i].strip().lower() and not name(en[i])]
print(f"  blocos={len(en)} | dialogo={len(PROSA)} | letreiro/typeset (fora do QA)={len(en)-len(PROSA)}")
print(f"  defeitos no dialogo: ingles_cru={len(ingles)} | negacao_perdida={len(negs)} | lines_encolhidas={len(enc)} | marcadores_PT-PT={len(ptpt)} | nao_traduzidas={len(idn)}")
for rot, lst in (("ingles_cru", ingles), ("negacao_perdida", negs), ("lines_encolhidas", enc), ("PT-PT", ptpt), ("nao_traduzidas", idn)):
    for i in lst[:3]:
        print(f"    [{rot}] {pt[i][:60]!r}   <- EN: {en[i][:48]!r}")
falhas = len(ingles) + len(negs) + len(enc) + len(ptpt) + len(idn)
pct = float(os.environ.get("QA_LIMITE_PCT", "15").replace(",", "."))
limite = max(5, int(pct / 100.0 * max(1, len(PROSA))))
if os.environ.get("QA_FORCE", "").strip().lower() in ("1", "true", "sim", "yes"):
    print(f"  QA_FORCE active: seguindo com {falhas} defeito(s) no dialogo (limite {limite})")
elif falhas > limite:
    print(f"  ERRO: {falhas} defeitos no dialogo (limite {limite} = {pct}% de {len(PROSA)} falas) - translation suspeita, abortando sem alterar o file")
    sys.exit(3)
else:
    print(f"  ok: {falhas} defeitos <= limite {limite} ({pct}% de {len(PROSA)} falas)")
PY
echo "== [3/4] checagem (porteiro)           : $(($(date +%s)-T))s"

# ---------- 4. mux: writes temp, VERIFICA, e so entao substitui ----------
T=$(date +%s)
if ffprobe -v error -select_streams s -show_entries stream_tags=title -of csv=p=0 "$ARQ" | grep -qix "$NOME"; then
  echo "error: ja existe faixa chamada '$NOME' neste file (use --name para outra)" >&2; exit 2
fi
[ "$BACKUP" = "1" ] && cp -n "$ARQ" "$DIR/.${BASE}.bak-$(date +%Y%m%d%H%M%S)" && echo "   backup criado"
# injecao da trilha new.
# mkvmerge e o path PADRAO: em releases com trilhas ASS/PGS o muxer do ffmpeg produz um MKV em que
# o mpv/Haruna desenha so a PRIMEIRA subtitle e ignora a adicionada (reproduzido 13/09/2026 com ffmpeg
# 7.0.2 e 9.0; nao e version, e a familia de file). ffmpeg fica como FALLBACK (ex.: MP4, ou host sem
# mkvtoolnix) — nesse caso a trilha pode nao renderizar em MKV complexo.
NSUB=$(ffprobe -v error -select_streams s -show_entries stream=index -of csv=p=0 "$ARQ" | wc -l)
if command -v mkvmerge >/dev/null 2>&1; then
  mkvmerge -o "$DIR/.translate.tmp.mkv" "$ARQ" --language 0:por --track-name "0:$NOME" --default-track 0:no "$TMP/ptbr.srt" >/dev/null
else
  echo "   warning: mkvmerge missing — muxando com ffmpeg (pode nao renderizar em MKV com ASS/PGS)" >&2
  ffmpeg -y -loglevel error -i "$ARQ" -i "$TMP/ptbr.srt" -map 0 -map 1:0 -c copy \
    -metadata:s:s:$NSUB language=por -metadata:s:s:$NSUB title="$NOME" -disposition:s:$NSUB 0 \
    "$DIR/.translate.tmp.mkv"
fi

# O Sonarr pode substituir o file enquanto a translation roda (upgrade para um release
# melhor): se o original sumiu, o ffprobe do DUR_A abaixo falharia e o script sairia com
# erro generico. Checando aqui, o desfecho e "pulado" (rc=2), e o trap limpa o tmp do mux.
if [ ! -f "$ARQ" ]; then
  echo "pulado: original sumiu durante a translation (upgrade no Sonarr); resultado descartado" >&2
  exit 2
fi

DUR_A=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$ARQ")
DUR_B=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$DIR/.translate.tmp.mkv")
ffprobe -v error -select_streams s -show_entries stream=index:stream_tags=language,title -of csv=p=0 "$DIR/.translate.tmp.mkv" > "$TMP/depois.txt"
N_SUBS_DEP=$(wc -l < "$TMP/depois.txt")
# todas as subtitles originais continuam la?
FALTANDO=$(comm -23 <(sed 's/^[0-9]*,//' "$TMP/antes.txt" | sort) <(sed 's/^[0-9]*,//' "$TMP/depois.txt" | sort) | wc -l)
OK=1
awk -v a="$DUR_A" -v b="$DUR_B" 'BEGIN{d=a-b; if (d<0) d=-d; exit (d>0.5)}' && : || { echo "   FALHA: duracao divergente ($DUR_A -> $DUR_B)"; OK=0; }
[ "$N_SUBS_DEP" -eq "$((N_SUBS_ANTES+1))" ] || { echo "   FALHA: subtitles $N_SUBS_ANTES -> $N_SUBS_DEP (esperado $((N_SUBS_ANTES+1)))"; OK=0; }
[ "$FALTANDO" -eq 0 ] || { echo "   FALHA: $FALTANDO subtitles originais desapareceram"; OK=0; }

# O Sonarr pode substituir o file enquanto a translation roda (upgrade para um release
# melhor): nesse caso o mv ressuscitaria a versao velha como file fantasma, fora do
# controle do Sonarr. Se o original sumiu, descarta o resultado e marca como pulado.
# rc=2 = "pulado" no app.py: registra no log como skip, sem alerta e sem status de falha.
if [ ! -f "$ARQ" ]; then
  rm -f "$DIR/.translate.tmp.mkv"
  echo "pulado: original sumiu durante a translation (upgrade no Sonarr); resultado descartado" >&2
  exit 2
fi

if [ "$OK" = "1" ]; then
  mv -f "$DIR/.translate.tmp.mkv" "$ARQ"
  MV_DONE=1
  echo "== [4/4] mux (verificado antes)        : $(($(date +%s)-T))s"
else
  rm -f "$DIR/.translate.tmp.mkv"
  echo "error: verificacao falhou; o file original NAO foi alterado" >&2; exit 4
fi

if [ "$VERIFICAR" = "1" ]; then
  DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$ARQ")
  for TS in $(awk -v d="$DUR" 'BEGIN{printf "%.0f %.0f", d*0.3, d*0.9}'); do
    rm -rf "$TMP/r" "$TMP/n"; mkdir -p "$TMP/r" "$TMP/n"
    SID=$(ffprobe -v error -select_streams s -show_entries stream=index -of csv=p=0 "$ARQ" | wc -l)
    mpv --no-config --no-audio --start="$TS" --frames=1 --vo=image --vo-image-format=png --vo-image-outdir="$TMP/r" --sid="$SID" "$ARQ" >/dev/null 2>&1 || true
    mpv --no-config --no-audio --start="$TS" --frames=1 --vo=image --vo-image-format=png --vo-image-outdir="$TMP/n" --sid=no "$ARQ" >/dev/null 2>&1 || true
    [ -f "$TMP/r/00000001.png" ] && P="$TMP/r/00000001.png" Q="$TMP/n/00000001.png" python3 -c "
from PIL import Image, ImageChops
import os
a=Image.open(os.environ['Q']).convert('L'); b=Image.open(os.environ['P']).convert('L')
d=sum(ImageChops.difference(a,b).histogram()[16:])/(a.size[0]*a.size[1])*100
print(f'   render ${TS}s: {d:.3f}% ' + ('OK' if d>0.05 else 'sem subtitle nesse instante'))" || true
  done
fi

echo
echo "== subtitles agora:"; sed 's/^/     /' "$TMP/depois.txt"
echo "== CONCLUIDO em $(($(date +%s)-T0))s -> faixa '$NOME' injetada em: $ARQ"
