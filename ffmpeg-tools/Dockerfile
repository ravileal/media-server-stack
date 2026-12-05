# ffmpeg-tools — imagem minima que DONA dos binarios estaticos ffmpeg/ffprobe.
#
# O download acontece no BUILD (estagio fetch), nunca no boot: o container de
# runtime nao tem curl e so' copia /opt/tools/* para o volume nomeado ffmpeg-bin.
# Mesmos artifacts usados por translator/Dockerfile e pelo player (johnvansickle).

# ---------- estagio 1: binarios estaticos (descartavel) ----------
FROM alpine:3.20 AS fetch
RUN apk add --no-cache curl xz-utils ca-certificates

ARG FFMPEG_URL=https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-amd64-static.tar.xz
RUN mkdir -p /out \
 && curl -fsSL --retry 3 -o /tmp/ffmpeg.tar.xz "$FFMPEG_URL" \
 && tar -xJf /tmp/ffmpeg.tar.xz -C /out \
 && cp "$(find /out -mindepth 2 -maxdepth 2 -type f -name ffmpeg  | head -1)" /out/ffmpeg \
 && cp "$(find /out -mindepth 2 -maxdepth 2 -type f -name ffprobe | head -1)" /out/ffprobe \
 && find /out -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} + \
 && chmod +x /out/ffmpeg /out/ffprobe \
 && rm -f /tmp/ffmpeg.tar.xz

# ---------- estagio 2: runtime sem rede e sem ferramentas de download ----------
FROM alpine:3.20
COPY --from=fetch /out/ /opt/tools/
