Leia `/home/ravi/AGENTS-DEVELOPMENT.md` inteiro antes de começar.

# Spec — translator mux só com ffmpeg (remove mkvtoolnix)

## Objetivo
Remover `mkvtoolnix`/`mkvmerge` da imagem do translator e usar só `ffmpeg` para injetar legenda PT-BR em MKV.

## Evidência (por que é seguro o suficiente)
- Baseline ffmpeg reproduzia falha (mpv mostrava só 1º bloco no 2º evento) em MKV ASS.
- `ffmpeg -max_interleave_delta 0 -c copy` corrigiu no teste (frames iguais à fonte nos 2 pontos; mux ok).
- Medição: imagem 754,34 MB -> 650,03 MB (-104,31 MB); RAM mux ffmpeg ~32-60 MB pico.

## Mudanças exigidas
1. `translator/Dockerfile`: remover instalação de `mkvtoolnix`/`binutils` e comentário que afirma mkvmerge NECESSARIO; manter ffmpeg/ffprobe conforme estado atual do main (não reverter o restore do 76e6938).
2. `scripts/translate-episode.sh`: tornar ffmpeg o caminho de mux; adicionar `-max_interleave_delta 0` no comando ffmpeg de mux; manter comportamento seguro (copia streams, metadata PT-BR, disposition default na nova faixa). Remover/ajustar dependência de mkvmerge/MKVTOOLNIX_IMAGE e mensagens desatualizadas. Não quebrar fluxo de extração/tradução/verificação.
3. `translator/app.py`: só se houver referência explícita a mkvmerge que fique mentirosa; caso contrário não tocar.

## Critério de aceite
- Dockerfile sem mkvtoolnix/mkvmerge.
- Script de mux usa ffmpeg com `-max_interleave_delta 0`.
- `bash -n scripts/translate-episode.sh` ok.
- Build da imagem no contexto do repo passa.
- Diff só nos arquivos necessários.

## Ban-list
Não fazer deploy, não mexer em outros serviços, não reverter commits de telegram/hub.
