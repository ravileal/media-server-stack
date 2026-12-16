#!/bin/sh
# Sobe o servidor WireGuard do perfil mockado a partir de /mock/server.conf
# (gerado por run pela lane, montado read-only; segredo nunca vai a log).
# Sem wg-quick de proposito: ip link + wg setconf + addr manual e' o caminho
# deterministico minimo (Address nao e' chave do wg setconf).
set -eu

CONF=/mock/server.conf
test -f "$CONF"

ADDR=$(awk -F' *= *' '/^Address/{print $2; exit}' "$CONF")
test -n "$ADDR"

ip link add wg0 type wireguard
# wg setconf so aceita as chaves do nucleo (PrivateKey/ListenPort/PublicKey/
# PresharedKey/AllowedIPs/Endpoint/PersistentKeepalive): Address/DNS/MTU/
# Table/PreUp/PostUp/PreDown/PostDown/SaveConfig sao do wg-quick e o setconf
# rejeita a linha inteira (provado na G1). Filtra p/ um conf temporario e
# passa ESSE ao setconf; o Address original segue lido acima p/ o ip addr.
grep -vE '^(Address|DNS|MTU|Table|PreUp|PostUp|PreDown|PostDown|SaveConfig)[[:space:]]*=' "$CONF" > /tmp/wg0-setconf.conf
wg setconf wg0 /tmp/wg0-setconf.conf
ip -4 addr add "$ADDR" dev wg0
ip link set wg0 up

# NAT de saida p/ a internet do host pela egress da bridge wgmock_net.
EGRESS=$(ip route show default | awk '{print $5; exit}')
test -n "$EGRESS"
iptables -t nat -A POSTROUTING -s 10.255.254.0/24 -o "$EGRESS" -j MASQUERADE
iptables -A FORWARD -i wg0 -o "$EGRESS" -j ACCEPT
iptables -A FORWARD -i "$EGRESS" -o wg0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT

# DNS local do tunel: dnsmasq escutando so na iface wg0 (bind-interfaces),
# upstream 1.1.1.1 via NAT.
WG_IP=$(printf '%s' "$ADDR" | cut -d/ -f1)
dnsmasq --interface=wg0 --bind-interfaces --no-resolv \
  --server=1.1.1.1 --port=53 --log-queries=no

touch /tmp/wg-mock-ready
echo "wg-mock up: tunel $ADDR, dnsmasq local em $WG_IP, NAT via $EGRESS"

exec sleep infinity
