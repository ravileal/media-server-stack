#!/bin/sh
# Publishes <route>.<domain> names over mDNS from inside the container.
#
# The container shares the host network (network_mode: host) and talks to the
# host avahi-daemon through the mounted D-Bus socket. The address is discovered
# at runtime, so a DHCP change needs no restart: the watchdog republishes every
# MDNS_REFRESH seconds when the IPv4 differs or the publisher is gone.

set -eu

MDNS_DOMAIN="${MDNS_DOMAIN:-}"
MDNS_NAMES="${MDNS_NAMES:-}"
MDNS_REFRESH="${MDNS_REFRESH:-15}"

log() {
  echo "mdns: $*"
}

if [ -z "$MDNS_DOMAIN" ] || [ -z "$MDNS_NAMES" ]; then
  log "MDNS_DOMAIN/MDNS_NAMES missing, nothing to publish"
  exit 0
fi

if [ ! -S /var/run/dbus/system_bus_socket ]; then
  echo "mdns: /var/run/dbus/system_bus_socket not mounted" >&2
  exit 78
fi

# IPv4 of the host, via the route to a public address (works on any LAN). The
# hostname fallback covers a namespace where the route lookup is unavailable.
discover_ip() {
  _ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')"
  if [ -z "$_ip" ]; then
    _ip="$(hostname -i 2>/dev/null | awk '{print $1; exit}')"
  fi
  printf '%s\n' "$_ip"
}

cleanup() {
  pkill avahi-publish 2>/dev/null || true
}
trap 'cleanup; exit 0' INT TERM

publish_all() {
  _ip="$1"
  for _name in $MDNS_NAMES; do
    avahi-publish -a -R "$_name.$MDNS_DOMAIN" "$_ip" &
  done
  # shellcheck disable=SC2086
  set -- $MDNS_NAMES
  log "publishing $_ip -> $# name(s)"
}

ip="$(discover_ip)"
while [ -z "$ip" ]; do
  sleep "$MDNS_REFRESH"
  ip="$(discover_ip)"
done

publish_all "$ip"

while :; do
  sleep "$MDNS_REFRESH"
  new_ip="$(discover_ip)"
  [ -n "$new_ip" ] || continue
  if [ "$new_ip" != "$ip" ] || ! pgrep avahi-publish >/dev/null 2>&1; then
    pkill avahi-publish 2>/dev/null || true
    ip="$new_ip"
    publish_all "$ip"
  fi
done
