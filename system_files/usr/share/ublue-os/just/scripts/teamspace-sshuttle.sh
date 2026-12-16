#!/usr/bin/env bash
#
# Unified Teamspace VPN using sshuttle + systemd-resolved split DNS.
#
# Routes private VPC / corporate CIDRs and domain-scoped DNS (default:
# *.boehringer.com) through a Teamspace EC2 bastion over AWS SSM/SSH so
# browsers, CLI/DB tools, IDEs, SSH, and local containers work transparently
# with real hostnames and ports.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=teamspace-common.sh
source "${SCRIPT_DIR}/teamspace-common.sh"

readonly SPLIT_DNS_HELPER="${SCRIPT_DIR}/teamspace-split-dns.sh"
readonly CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/teamspace-vpn/config"
readonly LOCK_FILE="${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}/teamspace-vpn.lock"
readonly DNS_IFACE="ts-dns0"
readonly DEFAULT_SPLIT_DOMAIN="*.boehringer.com"
readonly FALLBACK_DNS_IP="100.64.250.53"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

Starts a unified Teamspace sshuttle tunnel with domain-scoped split DNS
(via systemd-resolved) so browsers, CLI/DB tools, IDEs, and SSH reach
internal services using their real hostnames and ports.

Options:
  -p, --profile <name>     AWS profile name (default: interactive)
  -H, --host <alias>       SSH host alias from ~/.ssh/config (default: interactive)
  -d, --domain <domain>    Split-DNS domain(s), repeatable or comma-separated
                           (default: ${DEFAULT_SPLIT_DOMAIN})
  -s, --subnet <cidr>      Additional CIDR subnet to route (repeatable)
      --only-vpc           Route only discovered VPC CIDRs (+ any -s subnets),
                           omitting the default 10.0.0.0/8 and 172.16.0.0/12
  -x, --exclude <cidr>     Additional CIDR subnet to exclude (repeatable)
      --all-dns            Forward ALL host DNS via Teamspace (sshuttle --dns)
      --no-dns             Disable DNS forwarding (TCP CIDR routing only)
      --dns-ip <ip>        Override local split-DNS trigger IP (default: VPC base + 2)
      --to-ns <ip>         Override remote DNS server on EC2 (default: EC2 /etc/resolv.conf)
      --docker             Listen on 0.0.0.0:0 so Docker/Podman bridge containers can route
                           (listener is reachable from all interfaces; trusted networks only)
  -N, --auto-nets          Also pass -N to sshuttle to import remote EC2 routes
  -m, --method <method>    sshuttle firewall method (default: nft, or auto)
  -v, --verbose            Increase sshuttle verbosity (repeatable)
      --dry-run            Resolve config and print commands without running
      --cleanup            Remove any stale ${DNS_IFACE} interface & flush DNS caches
  -h, --help               Show this help

Optional config file: ${CONFIG_FILE}
  Supported keys (CLI flags always override):
    PROFILE, HOST, DOMAINS, SUBNETS, EXCLUDES, DNS_MODE (split|all|none),
    DNS_IP, TO_NS, METHOD, DOCKER (true|false), ONLY_VPC (true|false),
    AUTO_NETS (true|false)

Notes:
  • Do NOT invoke with sudo; sshuttle needs your user ~/.ssh/config and AWS
    credentials and invokes sudo internally only for firewall/DNS setup.
  • Disable "Secure DNS" (DNS-over-HTTPS / DoH) in your browser if internal
    *.boehringer.com names fail in the browser while working in the terminal.
  • For Docker/Podman containers: --network=host works out of the box. For bridge
    containers, pass --docker here and --dns <dns-ip> to container run.
EOF
}

# ---------------------------------------------------------------------------
# Defaults & optional config file loading
# ---------------------------------------------------------------------------
OPT_PROFILE=""
OPT_HOST=""
DNS_MODE="split"
OPT_DNS_IP=""
OPT_TO_NS=""
FIREWALL_METHOD=""
DOCKER_MODE=false
ONLY_VPC=false
AUTO_NETS=false
DRY_RUN=false
DO_CLEANUP=false
VERBOSITY=0

declare -a DOMAINS=("$DEFAULT_SPLIT_DOMAIN")
declare -a EXTRA_SUBNETS=()
declare -a EXTRA_EXCLUDES=()
DOMAINS_OVERRIDDEN=false

_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

_strip_quotes() {
  local s="$1"
  if [[ "$s" == \"*\" && "$s" == *\" ]]; then
    s="${s#\"}"
    s="${s%\"}"
  elif [[ "$s" == \'*\' && "$s" == *\' ]]; then
    s="${s#\'}"
    s="${s%\'}"
  fi
  printf '%s' "$s"
}

_parse_bool() {
  local key="$1" val="$2"
  case "$val" in
    true|false) printf '%s' "$val" ;;
    *) ts_die "Invalid boolean value for ${key} in ${CONFIG_FILE}: '${val}' (expected: true or false)." ;;
  esac
}

add_domains_from_string() {
  local raw="$1" item
  local -a parts=()
  IFS=', ' read -r -a parts <<<"$raw"
  for item in "${parts[@]+"${parts[@]}"}"; do
    [[ -n "$item" ]] && DOMAINS+=("$item")
  done
}

append_unique() {
  local -n _arr="$1"
  local val="$2"
  local item
  [[ -n "$val" ]] || return 0
  for item in "${_arr[@]+"${_arr[@]}"}"; do
    [[ "$item" == "$val" ]] && return 0
  done
  _arr+=("$val")
}

load_config_file() {
  [[ -f "$CONFIG_FILE" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    line="$(_trim "$line")"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || continue

    key="$(_trim "${line%%=*}")"
    val="$(_strip_quotes "$(_trim "${line#*=}")")"

    case "$key" in
      PROFILE)   OPT_PROFILE="$val" ;;
      HOST)      OPT_HOST="$val" ;;
      DNS_MODE)  DNS_MODE="$val" ;;
      DNS_IP)    OPT_DNS_IP="$val" ;;
      TO_NS)     OPT_TO_NS="$val" ;;
      METHOD)    FIREWALL_METHOD="$val" ;;
      DOCKER)    DOCKER_MODE="$(_parse_bool DOCKER "$val")" ;;
      ONLY_VPC)  ONLY_VPC="$(_parse_bool ONLY_VPC "$val")" ;;
      AUTO_NETS) AUTO_NETS="$(_parse_bool AUTO_NETS "$val")" ;;
      DOMAINS)
        if [[ -n "$val" ]]; then
          DOMAINS=()
          add_domains_from_string "$val"
        fi
        ;;
      SUBNETS)
        if [[ -n "$val" ]]; then
          read -r -a EXTRA_SUBNETS <<<"$val"
        fi
        ;;
      EXCLUDES)
        if [[ -n "$val" ]]; then
          read -r -a EXTRA_EXCLUDES <<<"$val"
        fi
        ;;
    esac
  done < "$CONFIG_FILE"
}

load_config_file

# ---------------------------------------------------------------------------
# Parse CLI arguments
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--profile)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_PROFILE="$2"; shift 2 ;;
    -H|--host)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_HOST="$2"; shift 2 ;;
    -d|--domain)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      if ! $DOMAINS_OVERRIDDEN; then
        DOMAINS=()
        DOMAINS_OVERRIDDEN=true
      fi
      add_domains_from_string "$2"; shift 2 ;;
    -s|--subnet)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      EXTRA_SUBNETS+=("$2"); shift 2 ;;
    --only-vpc)
      ONLY_VPC=true; shift ;;
    -x|--exclude)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      EXTRA_EXCLUDES+=("$2"); shift 2 ;;
    --all-dns)
      DNS_MODE="all"; shift ;;
    --no-dns)
      DNS_MODE="none"; shift ;;
    --dns-ip)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_DNS_IP="$2"; shift 2 ;;
    --to-ns)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_TO_NS="$2"; shift 2 ;;
    --docker)
      DOCKER_MODE=true; shift ;;
    -N|--auto-nets)
      AUTO_NETS=true; shift ;;
    -m|--method)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      FIREWALL_METHOD="$2"; shift 2 ;;
    -v|--verbose)
      VERBOSITY=$((VERBOSITY + 1)); shift ;;
    --dry-run)
      DRY_RUN=true; shift ;;
    --cleanup)
      DO_CLEANUP=true; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      ts_die "Unknown option: $1 (use --help for usage)" ;;
  esac
done

case "$DNS_MODE" in
  split|all|none) ;;
  *) ts_die "Invalid DNS_MODE '$DNS_MODE' (expected: split, all, or none)." ;;
esac

# ---------------------------------------------------------------------------
# Cleanup helper (uses whitelisted split-DNS helper for passwordless teardown)
# ---------------------------------------------------------------------------
teardown_split_dns() {
  if ip link show "$DNS_IFACE" >/dev/null 2>&1; then
    echo "🧹 Removing split-DNS interface ${DNS_IFACE}..."
  fi
  if ! sudo "$SPLIT_DNS_HELPER" down; then
    ts_warn "Could not clean up ${DNS_IFACE}. Run: $(basename "$0") --cleanup"
  fi
}

if $DO_CLEANUP; then
  echo "🧹 Cleaning up Teamspace VPN state..."
  teardown_split_dns
  echo "✅ Cleanup complete."
  exit 0
fi

# ---------------------------------------------------------------------------
# Upfront argument & config validation (fail before locking or calling AWS)
# ---------------------------------------------------------------------------
if [[ -n "$OPT_DNS_IP" ]]; then
  ts_validate_ipv4 "$OPT_DNS_IP" || ts_die "Invalid --dns-ip IPv4 address: '$OPT_DNS_IP'"
fi
if [[ -n "$OPT_TO_NS" ]]; then
  ts_validate_ipv4 "$OPT_TO_NS" || ts_die "Invalid --to-ns IPv4 address: '$OPT_TO_NS'"
fi
for cidr in "${EXTRA_SUBNETS[@]+"${EXTRA_SUBNETS[@]}"}"; do
  ts_validate_cidr "$cidr" || ts_die "Invalid subnet CIDR: '$cidr'"
done
for cidr in "${EXTRA_EXCLUDES[@]+"${EXTRA_EXCLUDES[@]}"}"; do
  ts_validate_cidr "$cidr" || ts_die "Invalid exclusion CIDR: '$cidr'"
done
if [[ -n "$FIREWALL_METHOD" ]]; then
  case "$FIREWALL_METHOD" in
    auto|nft|nat|tproxy) ;;
    *) ts_die "Invalid firewall method '$FIREWALL_METHOD' (expected: auto, nft, nat, or tproxy)." ;;
  esac
fi

# Normalize and validate split-DNS domains (e.g. "*.boehringer.com" -> "boehringer.com")
declare -a NORMALIZED_DOMAINS=()
declare -a ROUTING_DOMAINS=()
if [[ "$DNS_MODE" == "split" ]]; then
  for d in "${DOMAINS[@]+"${DOMAINS[@]}"}"; do
    norm="$(ts_normalize_split_domain "$d")" || ts_die "Invalid split-DNS domain: '$d'"
    append_unique NORMALIZED_DOMAINS "$norm"
    append_unique ROUTING_DOMAINS "~${norm}"
  done
  [[ ${#NORMALIZED_DOMAINS[@]} -gt 0 ]] || ts_die "At least one split-DNS domain is required (or pass --all-dns / --no-dns)."
fi

# ---------------------------------------------------------------------------
# Safety & dependency checks
# ---------------------------------------------------------------------------
if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  ts_die "Do not run $(basename "$0") as root/sudo. Run as your normal user so ~/.ssh/config and AWS SSO credentials work; the script calls sudo internally where needed."
fi

ts_require_cmd aws "Install AWS CLI v2."
ts_require_cmd session-manager-plugin "Install the AWS Session Manager plugin."
ts_require_cmd ssh
if ! $DRY_RUN; then
  ts_require_cmd sshuttle "Install sshuttle in the image."
fi

if [[ "$DNS_MODE" == "split" ]]; then
  ts_require_cmd ip
  ts_require_cmd resolvectl "systemd-resolved is required for split DNS (use --all-dns or --no-dns instead)."
  [[ -x "$SPLIT_DNS_HELPER" ]] || ts_die "Split-DNS helper not found or not executable: $SPLIT_DNS_HELPER"
  if ! $DRY_RUN && ! resolvectl status >/dev/null 2>&1; then
    ts_die "systemd-resolved is not running. Start it or pass --all-dns / --no-dns."
  fi
fi

if [[ -z "$FIREWALL_METHOD" ]]; then
  if command -v nft >/dev/null 2>&1; then
    FIREWALL_METHOD="nft"
  else
    FIREWALL_METHOD="auto"
  fi
fi

# ---------------------------------------------------------------------------
# Single-instance lock (prevent colliding firewall/DNS state)
# ---------------------------------------------------------------------------
LOCK_FD=""
if ! $DRY_RUN && command -v flock >/dev/null 2>&1; then
  mkdir -p -m 0700 -- "$(dirname -- "$LOCK_FILE")"
  exec {LOCK_FD}>>"$LOCK_FILE"
  if ! flock -n "$LOCK_FD"; then
    existing_pid="$(cat "$LOCK_FILE" 2>/dev/null || true)"
    ts_die "Another $(basename "$0") instance is already running${existing_pid:+ (PID $existing_pid)}. Stop it first."
  fi
  : > "$LOCK_FILE"
  printf '%s\n' "$$" > "$LOCK_FILE"
fi

# ---------------------------------------------------------------------------
# Select profile/host, ensure AWS SSO & EC2 running, discover VPC CIDRs/DNS
# ---------------------------------------------------------------------------
ts_select_profile_and_host "$OPT_PROFILE" "$OPT_HOST"
ts_ensure_sso_session "$TS_PROFILE"
ts_resolve_region "$TS_PROFILE"
ts_ensure_instance_running "$TS_PROFILE" "$TS_REGION" "$TS_INSTANCE_REF"
ts_discover_vpc_network "$TS_PROFILE" "$TS_REGION" "${TS_VPC_ID:-}"

# ---------------------------------------------------------------------------
# Build routed subnets and local exclusions
# ---------------------------------------------------------------------------
declare -a ROUTED_SUBNETS=()
if ! $ONLY_VPC; then
  append_unique ROUTED_SUBNETS "10.0.0.0/8"
  append_unique ROUTED_SUBNETS "172.16.0.0/12"
fi
for cidr in "${TS_VPC_CIDRS[@]+"${TS_VPC_CIDRS[@]}"}"; do
  append_unique ROUTED_SUBNETS "$cidr"
done
for cidr in "${EXTRA_SUBNETS[@]+"${EXTRA_SUBNETS[@]}"}"; do
  append_unique ROUTED_SUBNETS "$cidr"
done

if [[ ${#ROUTED_SUBNETS[@]} -eq 0 && "$AUTO_NETS" != "true" ]]; then
  ts_die "No subnets to route (VPC CIDR discovery returned none). Pass -s <cidr> or omit --only-vpc."
fi

# Resolve split-DNS trigger IP
DNS_TRIGGER_IP=""
if [[ "$DNS_MODE" == "split" ]]; then
  if [[ -n "$OPT_DNS_IP" ]]; then
    DNS_TRIGGER_IP="$OPT_DNS_IP"
  elif [[ -n "$TS_VPC_DNS_IP" ]]; then
    DNS_TRIGGER_IP="$TS_VPC_DNS_IP"
  else
    DNS_TRIGGER_IP="$FALLBACK_DNS_IP"
    ts_warn "Could not discover VPC DNS IP via ec2:DescribeVpcs; using fallback trigger IP ${DNS_TRIGGER_IP}."
  fi
  # Ensure DNS_TRIGGER_IP/32 is routed so TCP/53 fallback works (including fallback IP and --only-vpc).
  append_unique ROUTED_SUBNETS "${DNS_TRIGGER_IP}/32"
fi

# Auto-exclude all local IPv4 link subnets (LAN, Docker/Podman bridges, etc.)
declare -a EXCLUDED_SUBNETS=()
if command -v ip >/dev/null 2>&1; then
  while IFS= read -r route_line; do
    read -r route_dst _ route_dev _ <<<"$route_line"
    [[ "$route_dev" == "$DNS_IFACE" ]] && continue
    [[ "$route_dst" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || continue
    [[ -n "$DNS_TRIGGER_IP" && "$route_dst" == "${DNS_TRIGGER_IP}/32" ]] && continue
    append_unique EXCLUDED_SUBNETS "$route_dst"
  done < <(ip -4 route show proto kernel scope link 2>/dev/null || true)
fi
for cidr in "${EXTRA_EXCLUDES[@]+"${EXTRA_EXCLUDES[@]}"}"; do
  append_unique EXCLUDED_SUBNETS "$cidr"
done

# ---------------------------------------------------------------------------
# Assemble sshuttle command
# ---------------------------------------------------------------------------
LISTEN_ADDR="127.0.0.1:0"
$DOCKER_MODE && LISTEN_ADDR="0.0.0.0:0"

SSH_CMD="ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ConnectTimeout=15"

declare -a SSHUTTLE_CMD=(
  sshuttle
  "--method=${FIREWALL_METHOD}"
  --disable-ipv6
  -l "$LISTEN_ADDR"
  -e "$SSH_CMD"
  -r "$TS_HOST"
)

for ((v = 0; v < VERBOSITY; v++)); do
  SSHUTTLE_CMD+=(-v)
done

$AUTO_NETS && SSHUTTLE_CMD+=(-N)

case "$DNS_MODE" in
  split)
    SSHUTTLE_CMD+=("--ns-hosts=${DNS_TRIGGER_IP}")
    [[ -n "$OPT_TO_NS" ]] && SSHUTTLE_CMD+=("--to-ns=${OPT_TO_NS}")
    ;;
  all)
    SSHUTTLE_CMD+=(--dns)
    [[ -n "$OPT_TO_NS" ]] && SSHUTTLE_CMD+=("--to-ns=${OPT_TO_NS}")
    ;;
  none)
    ;;
esac

for cidr in "${EXCLUDED_SUBNETS[@]+"${EXCLUDED_SUBNETS[@]}"}"; do
  SSHUTTLE_CMD+=(-x "$cidr")
done

for cidr in "${ROUTED_SUBNETS[@]+"${ROUTED_SUBNETS[@]}"}"; do
  SSHUTTLE_CMD+=("$cidr")
done

# ---------------------------------------------------------------------------
# Summary banner
# ---------------------------------------------------------------------------
echo ""
echo "════════════════════════════════════════════════════════════════"
echo "🚀 Teamspace VPN (sshuttle)"
echo "   Profile:   ${TS_PROFILE} (${TS_REGION})"
echo "   Bastion:   ${TS_HOST} (${TS_INSTANCE_ID}${TS_VPC_ID:+, ${TS_VPC_ID}})"
echo "   Method:    ${FIREWALL_METHOD}  |  Listen: ${LISTEN_ADDR}"
echo "   Subnets:   ${ROUTED_SUBNETS[*]:-(auto-nets only)}"
if [[ ${#EXCLUDED_SUBNETS[@]} -gt 0 ]]; then
  echo "   Excluded:  ${EXCLUDED_SUBNETS[*]}"
fi
case "$DNS_MODE" in
  split)
    echo "   Split DNS: ${ROUTING_DOMAINS[*]} → ${DNS_TRIGGER_IP} (via ${DNS_IFACE}${OPT_TO_NS:+, remote NS: $OPT_TO_NS})"
    ;;
  all)
    echo "   DNS:       ALL host DNS via Teamspace${OPT_TO_NS:+ (remote NS: $OPT_TO_NS)}"
    ;;
  none)
    echo "   DNS:       disabled"
    ;;
esac
echo "════════════════════════════════════════════════════════════════"

if $DRY_RUN; then
  echo ""
  echo "🧪 Dry run — commands that would be executed:"
  if [[ "$DNS_MODE" == "split" ]]; then
    printf '  '
    printf '%q ' sudo "$SPLIT_DNS_HELPER" up "$DNS_TRIGGER_IP" "${NORMALIZED_DOMAINS[@]}"
    echo ""
  fi
  printf '  '
  printf '%q ' "${SSHUTTLE_CMD[@]}"
  echo ""
  exit 0
fi

# ---------------------------------------------------------------------------
# Configure split DNS & launch sshuttle with guaranteed cleanup
# ---------------------------------------------------------------------------
SPLIT_DNS_ACTIVE=false
CLEANUP_DONE=false
SSHUTTLE_PID=""

forward_signal() {
  local pid="$SSHUTTLE_PID"
  SSHUTTLE_PID=""
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  $CLEANUP_DONE && return 0
  CLEANUP_DONE=true
  forward_signal
  echo ""
  if $SPLIT_DNS_ACTIVE; then
    teardown_split_dns
  fi
  echo "✅ Teamspace VPN stopped."
}
trap cleanup EXIT
trap 'forward_signal; exit 130' INT
trap 'forward_signal; exit 143' TERM
trap 'forward_signal; exit 129' HUP

if [[ "$DNS_MODE" == "split" ]]; then
  echo ""
  echo "🌐 Configuring split DNS on ${DNS_IFACE} for: ${ROUTING_DOMAINS[*]}"
  SPLIT_DNS_ACTIVE=true
  sudo "$SPLIT_DNS_HELPER" up "$DNS_TRIGGER_IP" "${NORMALIZED_DOMAINS[@]}"
fi

echo ""
if [[ "$DNS_MODE" == "split" ]]; then
  echo "💡 Tip: If your browser has Secure DNS (DoH) enabled, disable it so it uses systemd-resolved."
fi
if $DOCKER_MODE; then
  echo "🐳 Docker/Podman bridge mode active (listening on 0.0.0.0). For bridge containers, pass: --dns ${DNS_TRIGGER_IP:-<vpc-dns-ip>}"
  ts_warn "The sshuttle listener is bound on all interfaces; use this mode only on trusted networks."
fi
echo "👉 Press Ctrl+C to disconnect."
echo ""

# Run sshuttle in the background and wait on it so INT/TERM/HUP traps fire
# immediately, forward SIGTERM to sshuttle (letting it clean up its nft/iptables
# rules first), and then let our EXIT trap tear down ts-dns0 cleanly.
set +e
"${SSHUTTLE_CMD[@]}" &
SSHUTTLE_PID=$!
wait "$SSHUTTLE_PID"
SSHUTTLE_RC=$?
SSHUTTLE_PID=""
set -e

# Exit code 130 (SIGINT) is a normal user disconnect.
if [[ $SSHUTTLE_RC -ne 0 && $SSHUTTLE_RC -ne 130 ]]; then
  exit "$SSHUTTLE_RC"
fi
