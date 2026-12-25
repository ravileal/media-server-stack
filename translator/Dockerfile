# translator — service de translation de subtitle embutida EN->PT-BR (Argos pb)
#
# Option A: MANTEM o ffmpeg (generalidade total — MKV, MP4, AVI, TS) e applies so a
# limpeza de baixo risco no pip (fruto baixo):
#   - remove numpy (~69 MB): medido — o ctranslate2 infere sem ele (o service so usa
#     translate_batch com lista de tokens, path que nao toca numpy)
#   - remove pip (~11 MB): nao e usado em runtime
#   - strip nos .so (~10 MB): binutils entra so para isso e sai na MESMA camada
#   - smoke test de translation no build: se a limpeza/strip quebrar o motor, o build FALHA
#
# O estagio "fetch" baixa ffmpeg/ffprobe ESTATICOS (~80 MB) em vez de install o pacote
# do Debian (~470 MB com as libs) e tambem baixa o modelo Argos.

# ---------- estagio 1: binarios estaticos + modelo (disposable) ----------
FROM debian:bookworm-slim AS fetch
RUN apt-get update && apt-get install -y --no-install-recommends \
      curl xz-utils unzip ca-certificates \
 && rm -rf /var/lib/apt/lists/*

ARG ARGOS_URL=https://argos-net.com/v1/translate-en_pb-1_9.argosmodel
RUN mkdir -p /tmp/am && curl -sSL --retry 3 -o /tmp/am/p.argosmodel "$ARGOS_URL" \
 && unzip -q /tmp/am/p.argosmodel -d /tmp/am/x \
 && SRC="$(dirname "$(find /tmp/am/x -name sentencepiece.model | head -1)")" \
 && mkdir -p /out/model && cp -a "$SRC"/. /out/model/ && rm -rf /tmp/am \
 && ls /out/model

# ffmpeg/ffprobe estaticos: o servico le as trilhas via ffprobe (app.py) e a jornada
# gera a fixture com o ffmpeg DESTA imagem. Sem o COPY abaixo os dois quebram em
# runtime (exec: "ffmpeg": executable file not found).
RUN curl -sSL --retry 3 -o /tmp/ffmpeg.tar.xz https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-amd64-static.tar.xz \
 && mkdir -p /tmp/ff /out/bin \
 && tar -xJf /tmp/ffmpeg.tar.xz -C /tmp/ff \
 && cp /tmp/ff/ffmpeg-*-amd64-static/ffmpeg /tmp/ff/ffmpeg-*-amd64-static/ffprobe /out/bin/ \
 && chmod +x /out/bin/ffmpeg /out/bin/ffprobe \
 && rm -rf /tmp/ff /tmp/ffmpeg.tar.xz \
 && /out/bin/ffmpeg -version | head -1

# ---------- estagio 2: image final ----------
FROM python:3.12-slim

# ffmpeg (estatico, copiado do estagio fetch) faz a extracao e o mux da legenda.
# O mux usa -max_interleave_delta 0 para evitar quebra de render de ASS em MKV
# (mpv desenhava so o 1o bloco sem esse ajuste). binutils entra so para o strip.
RUN apt-get update && apt-get install -y --no-install-recommends binutils \
 && pip install --no-cache-dir ctranslate2 sentencepiece pysubs2 \
 && pip uninstall -y numpy pip \
 && find /usr/local/lib/python3.12/site-packages -name '*.so' -exec strip -s {} + \
 && apt-get purge -y binutils && apt-get autoremove -y \
 && rm -rf /var/lib/apt/lists/*

# O modelo fica FORA do /root de proposito: a image roda como PUID:PGID (nao-root) e
# quem escreve na biblioteca e este processo — rodando como root, o .mkv muxado saia
# root:root e o *arr (uid 1000) nao conseguia mais substituir nem apagar o arquivo.
# O script acha o pacote via Path.home(), entao HOME aponta pro diretorio do modelo.
ENV HOME=/opt/argos
COPY --from=fetch /out/model/ /opt/argos/.local/share/argos-translate/packages/translate-en_pb-1_9/
COPY --from=fetch /out/bin/ffmpeg /out/bin/ffprobe /usr/local/bin/

WORKDIR /app
COPY scripts/translate-episode.sh /app/translate-episode.sh
COPY translator/app.py /app/app.py
COPY translator/subtitle_source.py /app/subtitle_source.py
COPY translator/cue_gate.py /app/cue_gate.py
# 0755 explicito, nao "chmod +x": o arquivo vem do contexto de build e pode chegar com
# modo restritivo (a copia no NTFS do e2e ficou 0711). Sobre 0711 o "+x" nao muda nada e
# o script fica EXECUTAVEL mas ILEGIVEL pro uid nao-root — o bash entao falha com
# "Permission denied" (RC=126) mesmo com o arquivo em maos.
RUN chmod 0755 /app/translate-episode.sh /app/subtitle_source.py /app/cue_gate.py

# Roda como o mesmo PUID/PGID dos outros servicos: o que ele escreve na biblioteca
# nasce com o dono certo. Daqui pra baixo tudo executa como esse usuario, inclusive
# o smoke test abaixo (se a limpeza quebrar a LEITURA como nao-root, o build falha).
ARG PUID=1000
ARG PGID=1000
# Rascunhos de traducao (/work), montado como volume nomeado no compose. O diretorio nasce
# com o dono do processo nao-root. O estado/fila mora no AniDeck (sem SQLite aqui).
RUN mkdir -p /work && chown ${PUID}:${PGID} /work
USER ${PUID}:${PGID}

# SMOKE TEST do build: prova que o motor translate de verdade depois da limpeza e do strip.
# (se falhar, o build aborta — nao existe image quebrada chegando em producao)
RUN python3 -c "\
import glob, pathlib, ctranslate2, sentencepiece as spm; \
p = glob.glob(str(pathlib.Path.home()) + '/.local/share/argos-translate/packages/translate-en_pb-*')[0]; \
sp = spm.SentencePieceProcessor(model_file=p + '/sentencepiece.model'); \
tr = ctranslate2.Translator(p + '/model', device='cpu', inter_threads=1, intra_threads=0, compute_type='auto'); \
h = tr.translate_batch([sp.encode('Where is the Soul Reaper?', out_type=str)], beam_size=4)[0].hypotheses[0]; \
out = sp.decode(h).replace(chr(0x2581), ' ').strip(); \
print('SMOKE OK:', out); \
assert out and 'Ceifador' in out, 'translation inesperada: ' + repr(out)"

# no container: python do sistema e ffmpeg/ffprobe estaticos
ENV TRADUZ_PY=/usr/local/bin/python3 \
    TRANSLATE_SCRIPT=/app/translate-episode.sh \
    TRADUZ_NOME=PT-BR \
    TRANSLATOR_SCRATCH_DIR=/work \
    ANIDECK_CALLBACK_URL=http://anideck:8481/api/v1/events/translation-job \
    PYTHONUNBUFFERED=1

EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
  CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health',timeout=4).status==200 else 1)"

CMD ["python3", "/app/app.py"]
