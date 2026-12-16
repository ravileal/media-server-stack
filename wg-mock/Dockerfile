# Servidor WireGuard real e local do perfil VPN mockado (e2e gated).
# Derivado do alpine JA presente no daemon: nenhum pull de imagem dedicada.
# drift: pacotes medidos no APKINDEX v3.25 do desenho (download ~0,92MB somados).
FROM alpine:latest

RUN apk add --no-cache \
      wireguard-tools \
      iproute2 \
      iptables \
      dnsmasq

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
