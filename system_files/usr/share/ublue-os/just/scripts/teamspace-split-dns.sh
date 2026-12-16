#!/usr/bin/env bash
# Root-scoped helper for Teamspace sshuttle split-domain DNS via systemd-resolved.
# Manages ONLY the dedicated dummy interface "ts-dns0" so real network interfaces
# are never modified.

set -Eeuo pipefail

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

readonly IFACE="ts-dns0"
readonly IFACE_ADDR="169.254.254.1/32"

_TS_DNS_ROLLBACK_NEEDED=false

die() { echo "❌ $*" >&2; exit 1; }

validate_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  local o1=$((10#${BASH_REMATCH[1]}))
  local o2=$((10#${BASH_REMATCH[2]}))
  local o3=$((10#${BASH_REMATCH[3]}))
  local o4=$((10#${BASH_REMATCH[4]}))
  (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 )) || return 1
  # Reject unspecified (0.0.0.0/8), loopback (127.0.0.0/8), and multicast/reserved/broadcast (>= 224.0.0.0)
  (( o1 != 0 && o1 != 127 && o1 < 224 ))
}

check_dns_ip_route_conflict() {
  local dns_ip="$1"
  local line

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    [[ "$line" =~ (^|[[:space:]])dev[[:space:]]+${IFACE}([[:space:]]|$) ]] && continue
    die "Refusing to override existing host route for ${dns_ip}/32: ${line}"
  done < <(ip -4 route show exact "${dns_ip}/32" 2>/dev/null || true)

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    [[ "$line" == default* ]] && continue
    [[ "$line" =~ (^|[[:space:]])dev[[:space:]]+${IFACE}([[:space:]]|$) ]] && continue
    die "Refusing to route ${dns_ip}/32 via ${IFACE}: conflicts with existing link route (${line})"
  done < <(ip -4 route show match "$dns_ip" scope link 2>/dev/null || true)

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    [[ "$line" =~ (^|[[:space:]])dev[[:space:]]+${IFACE}([[:space:]]|$) ]] && continue
    die "Refusing to route ${dns_ip}/32 via ${IFACE}: conflicts with existing local route (${line})"
  done < <(ip -4 route show table local match "$dns_ip" 2>/dev/null || true)
}

rollback_up() {
  if [[ "$_TS_DNS_ROLLBACK_NEEDED" == true ]]; then
    _TS_DNS_ROLLBACK_NEEDED=false
    ip link del dev "$IFACE" 2>/dev/null || true
  fi
}

normalize_domain() {
  local d="$1"
  d="${d#\*}"
  d="${d#~}"
  d="${d#.}"
  d="${d%.}"
  d="${d,,}"
  [[ "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ && "$d" != *".."* ]] || return 1
  printf '~%s\n' "$d"
}

cmd_up() {
  [[ $# -ge 2 ]] || die "Usage: $0 up <dns-ipv4> <domain> [domain...]"

  local dns_ip="$1"
  shift

  validate_ipv4 "$dns_ip" || die "Invalid IPv4 DNS address: $dns_ip"

  local -a routing_domains=()
  local raw norm
  for raw in "$@"; do
    norm="$(normalize_domain "$raw")" || die "Invalid split-DNS domain: $raw"
    routing_domains+=("$norm")
  done

  check_dns_ip_route_conflict "$dns_ip"

  ip link del dev "$IFACE" 2>/dev/null || true

  _TS_DNS_ROLLBACK_NEEDED=true
  trap rollback_up ERR EXIT
  trap 'rollback_up; exit 130' INT
  trap 'rollback_up; exit 143' TERM
  trap 'rollback_up; exit 129' HUP

  ip link add "$IFACE" type dummy
  ip addr add "$IFACE_ADDR" dev "$IFACE"
  ip link set "$IFACE" up
  sysctl -qw "net.ipv4.conf.${IFACE}.route_localnet=1"

  # Ensure systemd-resolved's link-bound socket can route to dns_ip before
  # sshuttle's OUTPUT nat rule redirects UDP/53 (and TCP/53 if in routed CIDRs).
  ip route replace "${dns_ip}/32" dev "$IFACE"

  # Wait up to 3.0s for systemd-resolved to register the new dummy link via netlink.
  local ready=false i
  for ((i = 0; i < 30; i++)); do
    if resolvectl status "$IFACE" >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 0.1
  done
  if [[ "$ready" != true ]]; then
    die "Timed out after 3.0s waiting for systemd-resolved to register interface ${IFACE}."
  fi

  resolvectl dns "$IFACE" "$dns_ip"
  resolvectl domain "$IFACE" "${routing_domains[@]}"
  resolvectl default-route "$IFACE" false
  resolvectl dnssec "$IFACE" false
  resolvectl flush-caches

  _TS_DNS_ROLLBACK_NEEDED=false
  trap - ERR EXIT INT TERM HUP
}

cmd_down() {
  if ip link show dev "$IFACE" >/dev/null 2>&1; then
    ip link del dev "$IFACE"
  fi
  resolvectl flush-caches 2>/dev/null || true
}

case "${1:-}" in
  up)
    shift
    cmd_up "$@"
    ;;
  down)
    cmd_down
    ;;
  *)
    die "Usage: $0 up <dns-ipv4> <domain...> | down"
    ;;
esac
