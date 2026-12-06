Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar

# Spec 03 — translator usa ffmpeg externo (FFPROBE_BIN)

Unidade de trabalho: Task 3 do plano `docs/superpowers/plans/2026-12-05-external-ffmpeg.md`.
Brief completo: `.superpowers/sdd/2026-12-05-external-ffmpeg/task-3-brief.md`.

Owner paths: `translator/app.py`, `translator/Dockerfile`, `translator/test-ffprobe-env.py` (novo).
Ban-list: `VERSION`, `CONTRACT`, comportamento de tradução, `app.py` além da linha 81, compose, player.
Interfaces consumidas da Task 1: volume `ffmpeg-bin` com `/opt/ffmpeg/ffprobe`; env `FFPROBE_BIN=/opt/ffmpeg/ffprobe`; mount `:ro`; fallback para `ffprobe` no PATH.
Critérios de aceite: helper `ffprobe_bin()` lendo env em tempo de chamada com fallback; teste com executável fake e fallback; nenhum argv literal `ffprobe` fora do helper; Dockerfile sem o COPY estático; build via setup.sh e probe PT-BR funcionando; commit com paths explícitos.
