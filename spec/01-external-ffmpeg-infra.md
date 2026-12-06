Leia `~/AGENTS-DEVELOPMENT.md` inteiro antes de começar

# Spec 01 — imagem tools e compose do ffmpeg externo

Unidade de trabalho: Task 1 do plano `docs/superpowers/plans/2026-12-05-external-ffmpeg.md`.
Brief completo: `.superpowers/sdd/2026-12-05-external-ffmpeg/task-1-brief.md`.

Owner paths: `ffmpeg-tools/Dockerfile`, `docker-compose.ffmpeg.yml`, `setup.sh`, `scripts/check-external-ffmpeg.sh`.
Ban-list: VERSION, CONTRACT, compose gerado em /opt/stacks/anime2, Dockerfiles de player/translator.
Critérios de aceite: ver Task 1 do brief — volume `ffmpeg-bin`, env `FFMPEG_BIN`/`FFPROBE_BIN`,
`service_completed_successfully`, mount `:ro`, check script com falha no baseline e sucesso depois.
