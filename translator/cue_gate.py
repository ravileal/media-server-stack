#!/usr/bin/env python3
"""cue_gate.py — sinal cooperativo de prioridade live entre app.py e translate-episode.sh.

O app.py (processo do servidor) cria/atualiza o arquivo `.live-active` no diretorio de
rascunho enquanto ha' um request `/cues` ativo; o translate-episode.sh (subprocesso batch)
chama `wait_live_flag()` antes de cada cue e pausa enquanto a flag existir e estiver fresca.

A idade e' medida pelo mtime (default 5 s) para que uma flag deixada por um processo que
morreu/foi morto nao pause o batch para sempre. O heartbeat do app.py renova o mtime
enquanto o live estiver traduzindo. Nao ha' lock entre processos: e' so' um aviso
cooperativo, entao o pior caso de crash e' uma pausa de ate' `max_age` segundos.
"""
import os
import time

FLAG_NAME = ".live-active"
DEFAULT_MAX_AGE = 5.0
DEFAULT_POLL_SECS = 0.1


def flag_path(scratch_dir=None) -> str:
    """Caminho da flag: TRANSLATOR_LIVE_FLAG explicito ou <scratch>/.live-active."""
    explicit = os.environ.get("TRANSLATOR_LIVE_FLAG", "").strip()
    if explicit:
        return explicit
    base = scratch_dir or os.environ.get("TRANSLATOR_SCRATCH_DIR") or "/work"
    return os.path.join(base, FLAG_NAME)


def max_age_secs(max_age=None) -> float:
    """Validade da flag em segundos (parametro, env ou default)."""
    if max_age is not None:
        try:
            return float(max_age)
        except (TypeError, ValueError):
            return DEFAULT_MAX_AGE
    raw = os.environ.get("TRANSLATOR_LIVE_FLAG_MAX_AGE", "").strip()
    if raw:
        try:
            value = float(raw)
            if value > 0:
                return value
        except ValueError:
            pass
    return DEFAULT_MAX_AGE


def live_flag_active(path, now=None, max_age=None) -> bool:
    """True so' se a flag existe e o mtime esta' dentro da janela de validade."""
    if not path:
        return False
    now = time.time() if now is None else float(now)
    try:
        mtime = os.path.getmtime(path)
    except OSError:
        return False
    return (now - mtime) <= max_age_secs(max_age)


def wait_live_flag(path=None, max_age=None, poll_secs=None,
                   now_fn=time.time, sleep_fn=time.sleep) -> None:
    """Pausa enquanto a flag live estiver ativa/fresca; sai quando some ou fica obsoleta."""
    target = flag_path() if path is None else path
    if not target:
        return
    poll = DEFAULT_POLL_SECS if poll_secs is None else float(poll_secs)
    while live_flag_active(target, now=now_fn(), max_age=max_age):
        sleep_fn(poll)
