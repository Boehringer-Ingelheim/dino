#!/usr/bin/env bash
# Connect to a Teamspace EC2 instance via SSH over AWS SSM.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=teamspace-common.sh
source "${SCRIPT_DIR}/teamspace-common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options] [-- <ssh-args...>]

Connects to a Teamspace EC2 instance via SSH over AWS SSM.
Starts the instance and waits for SSM Online status if it is stopped.
Omitted options fall back to interactive selection.

Options:
  -p, --profile <name>    AWS profile name
  -H, --host <alias|id>   SSH host alias or EC2 instance ID
  -r, --region <region>   Override AWS region
  -h, --help              Show this help

Example alias:
  alias ts-dev='ujust teamspace-connect -p MyTeamspace -H i-0123456789abcdef0'
EOF
}

OPT_PROFILE=""
OPT_HOST=""
OPT_REGION=""
declare -a EXTRA_SSH_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--profile)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_PROFILE="$2"; shift 2 ;;
    -H|--host)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_HOST="$2"; shift 2 ;;
    -r|--region)
      [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
      OPT_REGION="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift
      EXTRA_SSH_ARGS=("$@")
      break ;;
    *)
      ts_die "Unknown option: $1 (use --help for usage)" ;;
  esac
done

ts_require_cmd aws "Install AWS CLI v2."
ts_require_cmd session-manager-plugin "Install the AWS Session Manager plugin."
ts_require_cmd ssh

ts_select_profile_and_host "$OPT_PROFILE" "$OPT_HOST"
ts_ensure_sso_session "$TS_PROFILE"
ts_resolve_region "$TS_PROFILE" "$OPT_REGION"
ts_ensure_instance_running "$TS_PROFILE" "$TS_REGION" "$TS_INSTANCE_REF"

echo ""
echo "🔗 Connecting: ssh ${EXTRA_SSH_ARGS[*]:+${EXTRA_SSH_ARGS[*]} }${TS_HOST}"
echo ""

exec ssh "${EXTRA_SSH_ARGS[@]+"${EXTRA_SSH_ARGS[@]}"}" "$TS_HOST"
