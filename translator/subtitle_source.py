#!/usr/bin/env python3
"""subtitle_source.py — escolha e validacao da legenda fonte (EN -> PT-BR).

Regra unica usada pelo translator (app.py) e pelo scripts/translate-episode.sh:
  - so trilhas de texto sao traduziveis (imagem fica de fora);
  - faixa PT de texto existente -> terminal `has_pt`;
  - candidatas embutidas pontuadas por titulo/idioma/default; `forced` descartada;
  - validacao de conteudo (prosa inglesa x letreiro/romaji) antes de aceitar;
  - legenda externa na mesma pasta (mesmo stem, .srt/.ass/.ssa/.vtt) como fallback;
  - nenhuma fonte valida -> `none` com detalhe.

CLI:
  python3 translator/subtitle_source.py select --video <path> [--ffprobe <bin>]
  python3 translator/subtitle_source.py validate --file <path>
"""
import argparse
import json
import os
import re
import subprocess
import sys

PT_LANGS = frozenset({
    "por", "pt", "pt-br", "pt_br", "ptbr", "pob", "pb", "bra",
    "portuguese", "portugues", "português", "brazil", "brasil",
})
TEXT_CODECS = frozenset({"subrip", "ass", "ssa", "mov_text", "webvtt", "text"})
COMMON_EN = frozenset({
    "the", "you", "what", "is", "are", "don't", "it's", "and", "to", "of", "in",
    "that", "this", "we", "they", "not", "no", "have", "do", "be", "with", "for",
    "on", "me", "my", "your", "he", "she", "i",
})

TITLE_STRONG_POSITIVE = frozenset({"full", "complete", "dialogue", "basic"})
TITLE_POSITIVE = frozenset({"subtitle", "subtitles", "english", "eng", "default"})
TITLE_STRONG_NEGATIVE = frozenset({
    "signs", "songs", "nep", "neps", "op", "ed", "opening", "ending",
    "karaoke", "romaji", "honorifics", "typeset", "styled", "stylized",
    "commentary", "lyrics",
})
TITLE_DUBTITLE = frozenset({"dubtitle", "dubtitles"})

_PT_RE = re.compile(
    r"(^|[^a-z0-9])(por|pt|pt-br|pt_br|ptbr|pob|pb|bra|"
    r"portug[a-z]*|brazil[a-z]*|brasil[a-z]*)(?=$|[^a-z0-9])",
    re.IGNORECASE,
)
_WORD_RE = re.compile(r"[a-z0-9]+")
_HEARING_IMPAIRED_RE = re.compile(r"\bhearing\s+impaired\b", re.IGNORECASE)
_COMMON_EN_RE = re.compile(
    r"\b(the|you|what|is|are|don't|it's|and|to|of|in|that|this|we|they|not|no|"
    r"have|do|be|with|for|on|me|my|your|he|she|i)\b",
    re.IGNORECASE,
)
_ASS_TAG_RE = re.compile(r"\{[^}]*\}")
_HTML_TAG_RE = re.compile(r"</?[A-Za-z][A-Za-z0-9]*(?:\s[^<>]{0,120})?/?>")
_ENTITY_RE = re.compile(r"&[A-Za-z]{2,8};|&#\d{2,5};")


def _clean_text(text):
    if not text:
        return ""
    t = _ASS_TAG_RE.sub(" ", text)
    t = _HTML_TAG_RE.sub(" ", t)
    t = _ENTITY_RE.sub(" ", t)
    t = t.replace("\\N", " ").replace("\\n", " ").replace("\\h", " ")
    return re.sub(r"\s+", " ", t.replace("\n", " ")).strip()


def is_portuguese(lang, title=None):
    """True quando a tag de idioma ou o titulo indicam portugues."""
    for value in (lang, title):
        if not value:
            continue
        if _PT_RE.search(str(value)):
            return True
    return False


def is_text_codec(codec):
    return bool(codec) and str(codec).strip().lower() in TEXT_CODECS


def is_prose(text):
    """Fala de dialogo (nao letreiro/romaji/typeset)."""
    if not text:
        return False
    t = text.strip()
    if len(t) < 12 or len(t.split()) < 3:
        return False
    letters = [c for c in t if c.isalpha()]
    if len(letters) < 6:
        return False
    upper = sum(1 for c in letters if c.isupper())
    if upper / len(letters) > 0.8:
        return False
    return True


def score_track(track):
    """Pontuacao da trilha: titulo/tag + idioma + disposicao default."""
    track = track or {}
    tags = track.get("tags") or {}
    title = str(tags.get("title") or "")
    lower = title.lower()
    tokens = set(_WORD_RE.findall(lower))
    score = 0
    if tokens & TITLE_STRONG_POSITIVE:
        score += 10
    if tokens & TITLE_POSITIVE:
        score += 3
    if tokens & TITLE_STRONG_NEGATIVE:
        score -= 10
    if tokens & TITLE_DUBTITLE:
        score -= 4
    if "sdh" in tokens or _HEARING_IMPAIRED_RE.search(title):
        score -= 2
    lang = str(tags.get("language") or "").strip().lower()
    if lang in ("eng", "en"):
        score += 10
    elif lang in ("", "und"):
        pass
    else:
        score -= 5
    disposition = track.get("disposition") or {}
    if disposition.get("default"):
        score += 2
    return score


def _nb_cues(track):
    value = (track or {}).get("nb_cues")
    if isinstance(value, (int, float)):
        return int(value)
    tags = (track or {}).get("tags") or {}
    raw = tags.get("NUMBER_OF_FRAMES") or tags.get("nb_cues")
    try:
        return int(raw)
    except (TypeError, ValueError):
        return 0


def _is_subtitle_stream(track):
    if not isinstance(track, dict):
        return False
    if track.get("codec_type") == "subtitle":
        return True
    return is_text_codec(track.get("codec_name"))


def _external_candidates(video_path):
    if not video_path:
        return []
    video_path = os.path.abspath(video_path)
    folder = os.path.dirname(video_path)
    base = os.path.basename(video_path)
    stem, _ = os.path.splitext(base)
    if not folder or not os.path.isdir(folder):
        return []
    out = []
    try:
        entries = sorted(os.listdir(folder))
    except OSError:
        return []
    for name in entries:
        full = os.path.join(folder, name)
        if not os.path.isfile(full):
            continue
        if not name.lower().startswith(stem.lower() + "."):
            continue
        _, ext = os.path.splitext(name)
        if ext.lower() not in (".srt", ".ass", ".ssa", ".vtt"):
            continue
        rest = name[len(stem) + 1:]
        rest_stem, _ = os.path.splitext(rest)
        if is_portuguese(None, rest) or is_portuguese(None, name):
            continue
        tokens = set(_WORD_RE.findall(rest_stem.lower()))
        explicit = bool(tokens & {"en", "eng", "english"})
        out.append({
            "kind": "external",
            "stream_index": None,
            "path": full,
            "lang": "eng" if explicit else None,
            "title": name,
            "score": 10 if explicit else 0,
        })
    out.sort(key=lambda c: (-c["score"], c["path"]))
    return out


def candidates(streams, video_path):
    """Escolhe candidatas de legenda a partir dos streams do ffprobe."""
    streams = streams or []
    subs = [s for s in streams if _is_subtitle_stream(s)]
    for track in subs:
        tags = track.get("tags") or {}
        if not is_text_codec(track.get("codec_name")):
            continue
        if is_portuguese(tags.get("language"), tags.get("title")):
            return {"status": "has_pt", "candidates": []}

    embedded = []
    for track in subs:
        if not is_text_codec(track.get("codec_name")):
            continue
        tags = track.get("tags") or {}
        disposition = track.get("disposition") or {}
        if disposition.get("forced"):
            continue
        if is_portuguese(tags.get("language"), tags.get("title")):
            continue
        embedded.append({
            "kind": "embedded",
            "stream_index": track.get("index"),
            "path": None,
            "lang": tags.get("language"),
            "title": tags.get("title") or None,
            "score": score_track(track),
            "_nb_cues": _nb_cues(track),
            "_index": track.get("index") if isinstance(track.get("index"), int) else 10**9,
        })
    embedded.sort(key=lambda c: (-c["score"], -c["_nb_cues"], c["_index"]))
    for c in embedded:
        c.pop("_nb_cues", None)
        c.pop("_index", None)

    external = _external_candidates(video_path)
    all_cands = embedded + external
    if all_cands:
        return {"status": "candidates", "candidates": all_cands}

    if not subs:
        detail = "sem faixas de legenda"
    elif not any(is_text_codec(s.get("codec_name")) for s in subs):
        detail = "apenas legendas em imagem"
    elif all((s.get("disposition") or {}).get("forced") for s in subs):
        detail = "apenas legendas forcadas"
    else:
        detail = "nenhuma legenda traduzivel"
    return {"status": "none", "candidates": [], "detail": detail}


def validate_content(texts):
    """Aprova conteudo com prosa inglesa suficiente (rejeita romaji/letreiro)."""
    if not texts:
        return False
    cleaned = [_clean_text(t) for t in texts]
    total = len(cleaned)
    prose_flags = [is_prose(t) for t in cleaned]
    prosa = sum(1 for flag in prose_flags if flag)
    if prosa < 5:
        return False
    if not (prosa / total >= 0.25 or prosa >= 20):
        return False
    with_english = sum(
        1 for text, flag in zip(cleaned, prose_flags)
        if flag and _COMMON_EN_RE.search(text)
    )
    return with_english / prosa >= 0.20


def probe_streams(video, ffprobe="ffprobe"):
    try:
        proc = subprocess.run(
            [ffprobe, "-v", "error", "-print_format", "json", "-show_streams", video],
            capture_output=True, text=True, timeout=120)
    except (subprocess.SubprocessError, OSError):
        return []
    if proc.returncode != 0:
        return []
    try:
        data = json.loads(proc.stdout or "{}")
    except ValueError:
        return []
    return data.get("streams") or []


def _parse_srt_fallback(path):
    try:
        raw = open(path, "r", encoding="utf-8", errors="replace").read()
    except OSError:
        return []
    blocks = re.split(r"\r?\n\s*\r?\n", raw.replace("\r\n", "\n"))
    cues = []
    for block in blocks:
        lines = [ln.strip() for ln in block.split("\n")]
        kept = []
        for ln in lines:
            if not ln:
                continue
            if re.fullmatch(r"\d+", ln):
                continue
            if "-->" in ln:
                continue
            kept.append(ln)
        if kept:
            cues.append(_clean_text(" ".join(kept)))
    return cues


def read_cues(path):
    try:
        import pysubs2  # type: ignore
    except Exception:
        return _parse_srt_fallback(path)
    try:
        subs = pysubs2.load(path, encoding="utf-8")
        return [e.text for e in subs if getattr(e, "type", "Dialogue") == "Dialogue"]
    except Exception:
        return _parse_srt_fallback(path)


def _cmd_select(args):
    streams = probe_streams(args.video, args.ffprobe)
    result = candidates(streams, args.video)
    print(json.dumps(result, ensure_ascii=False))
    return 0


def _cmd_validate(args):
    texts = read_cues(args.file)
    ok = validate_content(texts)
    print("ok" if ok else "reject")
    return 0 if ok else 1


def main(argv=None):
    parser = argparse.ArgumentParser(prog="subtitle_source.py")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_sel = sub.add_parser("select")
    p_sel.add_argument("--video", required=True)
    p_sel.add_argument("--ffprobe", default=os.environ.get("FFPROBE_BIN") or "ffprobe")
    p_sel.set_defaults(func=_cmd_select)
    p_val = sub.add_parser("validate")
    p_val.add_argument("--file", required=True)
    p_val.set_defaults(func=_cmd_validate)
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
