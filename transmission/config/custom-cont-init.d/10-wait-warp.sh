#!/bin/bash
# Wait for WARP SOCKS5 proxy (container warp, porta interna 1080) before starting transmission.
# Prevents the boot-window stall: transmission starting before the proxy is ready
# poisons the peer cache with failed connections (peers flagged P, 0% forever).
# 30/ago/2026: aponta pra warp:1080 (media_net) — o antigo 127.0.0.1:40001
# (porta publicada do warp) não existe mais dentro do container.

echo "[custom-init] Waiting for WARP SOCKS5 proxy on warp:1080..."
for i in $(seq 1 120); do
  if curl -sf --socks5-hostname warp:1080 --max-time 5 https://1.1.1.1/cdn-cgi/trace -o /dev/null 2>/dev/null; then
    echo "[custom-init] WARP SOCKS5 proxy is UP (attempt $i)"
    exit 0
  fi
  sleep 5
done
echo "[custom-init] WARNING: WARP SOCKS5 proxy did not respond after 10 min. Starting anyway (proxy may be down)."
exit 0
