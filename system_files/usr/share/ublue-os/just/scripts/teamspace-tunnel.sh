#!/usr/bin/env bash
# Forward a local port to a remote host:port through a Teamspace EC2 instance via AWS SSM.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=teamspace-common.sh
source "${SCRIPT_DIR}/teamspace-common.sh"

usage() {
  cat <<EOF
Usage:
  $(basename "$0") [options]
  $(basename "$0") <instance-name-or-id> <local-port> <target-host> <target-port> [profile]

Starts an AWS SSM port forwarding session (localhost:<local-port> -> <target-host>:<target-port>)
via a Teamspace EC2 instance. Any omitted option is prompted interactively.

Options:
  -p, --profile <name>        AWS profile name
  -H, --host <alias|id|name>  EC2 instance ID, SSH host alias, or EC2 Name tag
  -l, --local-port <port>     Local listening port (1-65535)
  -t, --target-host <host>    Remote target hostname or IPv4 address
  -P, --target-port <port>    Remote target port (1-65535)
  -r, --region <region>       Override AWS region
  -h, --help                  Show this help

Example alias:
  alias ts-pg='ujust teamspace-tunnel -p MyTeamspace -H i-0123456789abcdef0 -l 15432 -t pgdb.internal -P 5432'
EOF
}

OPT_PROFILE=""
OPT_HOST=""
LOCAL_PORT=""
TARGET_HOST=""
TARGET_PORT=""
OPT_REGION="${AWS_REGION:-}"
USE_FLAGS=false
declare -a POSITIONALS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--profile)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_PROFILE="$2"; USE_FLAGS=true; shift 2 ;;
    -H|--host)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_HOST="$2"; USE_FLAGS=true; shift 2 ;;
    -l|--local-port)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      LOCAL_PORT="$2"; USE_FLAGS=true; shift 2 ;;
    -t|--target-host)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      TARGET_HOST="$2"; USE_FLAGS=true; shift 2 ;;
    -P|--target-port)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      TARGET_PORT="$2"; USE_FLAGS=true; shift 2 ;;
    -r|--region)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_REGION="$2"; USE_FLAGS=true; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; POSITIONALS+=("$@"); break ;;
    -*)
      ts_die "Unknown option: $1 (use --help for usage)" ;;
    *)
      POSITIONALS+=("$1"); shift ;;
  esac
done

if [[ ${#POSITIONALS[@]} -gt 0 ]]; then
  if $USE_FLAGS; then
    ts_die "Do not mix named flags with positional arguments (use --help for usage)."
  fi
  if [[ ${#POSITIONALS[@]} -lt 4 || ${#POSITIONALS[@]} -gt 5 ]]; then
    usage >&2
    exit 1
  fi
  OPT_HOST="${POSITIONALS[0]}"
  LOCAL_PORT="${POSITIONALS[1]}"
  TARGET_HOST="${POSITIONALS[2]}"
  TARGET_PORT="${POSITIONALS[3]}"
  if [[ ${#POSITIONALS[@]} -eq 5 ]]; then
    OPT_PROFILE="${POSITIONALS[4]}"
  else
    OPT_PROFILE="${AWS_PROFILE:-}"
  fi
fi

# Validate any already-supplied parameters BEFORE calling AWS or starting EC2
if [[ -n "$LOCAL_PORT" ]] && ! ts_validate_port "$LOCAL_PORT"; then
  ts_die "Invalid local port: '$LOCAL_PORT' (expected 1-65535)."
fi
if [[ -n "$TARGET_PORT" ]] && ! ts_validate_port "$TARGET_PORT"; then
  ts_die "Invalid target port: '$TARGET_PORT' (expected 1-65535)."
fi
if [[ -n "$TARGET_HOST" ]] && ! ts_validate_hostname "$TARGET_HOST"; then
  ts_die "Invalid target host: '$TARGET_HOST'."
fi

ts_require_cmd aws "Install AWS CLI v2."
ts_require_cmd session-manager-plugin "Install the AWS Session Manager plugin."
ts_require_cmd jq "Install jq for safe JSON parameter encoding."

# Resolve profile & instance:
# - If both OPT_HOST and OPT_PROFILE are given (e.g. EC2 Name tag not in ~/.ssh/config),
#   allow direct pass-through without requiring ~/.ssh/config.
# - Otherwise select via ~/.ssh/config using ts_select_profile_and_host.
if [[ -n "$OPT_HOST" && -n "$OPT_PROFILE" ]]; then
  TS_PROFILE="$OPT_PROFILE"
  TS_INSTANCE_REF="$OPT_HOST"
else
  ts_select_profile_and_host "$OPT_PROFILE" "$OPT_HOST"
fi

if [[ -z "$LOCAL_PORT" ]]; then
  read -rp "❯ Local port: " LOCAL_PORT
  ts_validate_port "$LOCAL_PORT" || ts_die "Invalid local port: '$LOCAL_PORT' (expected 1-65535)."
fi
if [[ -z "$TARGET_HOST" ]]; then
  read -rp "❯ Target host: " TARGET_HOST
  ts_validate_hostname "$TARGET_HOST" || ts_die "Invalid target host: '$TARGET_HOST'."
fi
if [[ -z "$TARGET_PORT" ]]; then
  read -rp "❯ Target port: " TARGET_PORT
  ts_validate_port "$TARGET_PORT" || ts_die "Invalid target port: '$TARGET_PORT' (expected 1-65535)."
fi

ts_ensure_sso_session "$TS_PROFILE"
ts_resolve_region "$TS_PROFILE" "$OPT_REGION"
ts_ensure_instance_running "$TS_PROFILE" "$TS_REGION" "$TS_INSTANCE_REF"

SSM_PARAMS="$(jq -cn \
  --arg host "$TARGET_HOST" \
  --arg tport "$TARGET_PORT" \
  --arg lport "$LOCAL_PORT" \
  '{host: [$host], portNumber: [$tport], localPortNumber: [$lport]}')"

echo "🚀 Starting port forwarding:"
echo "   localhost:${LOCAL_PORT} → ${TARGET_HOST}:${TARGET_PORT} (via ${TS_INSTANCE_ID})"
echo ""

exec aws --profile "$TS_PROFILE" ssm start-session \
  --region "$TS_REGION" \
  --target "$TS_INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters "$SSM_PARAMS"
