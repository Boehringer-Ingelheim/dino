#!/usr/bin/env bash
# Manage Teamspace AWS SSO profiles (~/.aws/config) and SSH-over-SSM hosts (~/.ssh/config).

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=teamspace-common.sh
source "${SCRIPT_DIR}/teamspace-common.sh"

DEFAULT_REGION="eu-west-1"
DEFAULT_ROLE="BI-WCDEUseCases"
DEFAULT_SSO_URL="https://d-936706e69b.awsapps.com/start"

# ── temp files & rollback trap ───────────────────────────────────────────────

_WORK_DIR=""
_ROLLBACK_AWS_SNAPSHOT=""
_cleanup() {
  if [[ -n "$_ROLLBACK_AWS_SNAPSHOT" && -f "$_ROLLBACK_AWS_SNAPSHOT" ]]; then
    ts_atomic_write_file "$TS_AWS_CONFIG" "$_ROLLBACK_AWS_SNAPSHOT" 0600 2>/dev/null || true
    _ROLLBACK_AWS_SNAPSHOT=""
  fi
  if [[ -n "$_WORK_DIR" && -d "$_WORK_DIR" ]]; then
    rm -rf -- "$_WORK_DIR"
  fi
}
trap _cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

_WORK_DIR="$(mktemp -d)"
chmod 0700 "$_WORK_DIR"
_make_temp() {
  mktemp "${_WORK_DIR}/tmp.XXXXXX"
}

# ── helpers ──────────────────────────────────────────────────────────────────

check_aws_dependencies() {
  ts_require_cmd aws "Required: AWS CLI v2 + Session Manager plugin."
  ts_require_cmd session-manager-plugin "Required: AWS CLI v2 + Session Manager plugin."
}

_profile_exists_in_managed() {
  local target="$1"
  local _raw _p
  _raw="$(ts_list_managed_profiles "$TS_AWS_CONFIG")" || exit 1
  [[ -n "$_raw" ]] || return 1
  while IFS= read -r _p; do
    [[ "$_p" == "$target" ]] && return 0
  done <<<"$_raw"
  return 1
}

# Parse tab-separated `InstanceId\tName` output into parallel arrays
# _EC2_IDS and _EC2_NAMES, preserving spaces in EC2 Name tags.
declare -a _EC2_IDS=()
declare -a _EC2_NAMES=()
_parse_ec2_lines_to_entries() {
  local raw="$1"
  _EC2_IDS=()
  _EC2_NAMES=()
  local _line _iid _iname
  while IFS= read -r _line || [[ -n "$_line" ]]; do
    _line="${_line%$'\r'}"
    [[ -z "$_line" ]] && continue
    IFS=$'\t' read -r _iid _iname <<<"$_line"
    [[ -z "$_iid" || "$_iid" == "None" ]] && continue
    [[ "$_iname" == "None" ]] && _iname=""
    _EC2_IDS+=("$_iid")
    _EC2_NAMES+=("$_iname")
  done <<<"$raw"
}

# ── init: ensure managed blocks exist ────────────────────────────────────────

ensure_managed_aws() {
  mkdir -p -m 0700 "$(dirname -- "$TS_AWS_CONFIG")"
  if [[ ! -f "$TS_AWS_CONFIG" ]]; then
    install -m 0600 /dev/null "$TS_AWS_CONFIG"
  fi
  grep -qF "$TS_MARKER_BEGIN" "$TS_AWS_CONFIG" 2>/dev/null && return 0

  echo "⚡ Initializing managed block in ${TS_AWS_CONFIG}..."
  ts_backup_file "$TS_AWS_CONFIG" 0600

  # Detect profile names: any [profile X] (except default) that has a matching
  # [sso-session X] block AND both sso_account_id and sso_role_name.
  mapfile -t _FOUND < <(
    awk '
      { sub(/\r$/, "") }
      /^\[/ {
        sec_type = ""; sec_name = ""
        if ($0 ~ /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          sec_type = "profile"
          sec_name = $0
          sub(/^\[profile[[:space:]]+/, "", sec_name)
          sub(/\][[:space:]]*$/, "", sec_name)
          if (!(sec_name in seen_order)) {
            seen_order[sec_name] = 1
            order[++n_order] = sec_name
          }
        } else if ($0 ~ /^\[sso-session[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          sec_type = "sso"
          sec_name = $0
          sub(/^\[sso-session[[:space:]]+/, "", sec_name)
          sub(/\][[:space:]]*$/, "", sec_name)
          has_sso[sec_name] = 1
        }
        next
      }
      sec_type == "profile" && /^[[:space:]]*sso_account_id[[:space:]]*=/ { has_id[sec_name] = 1 }
      sec_type == "profile" && /^[[:space:]]*sso_role_name[[:space:]]*=/  { has_role[sec_name] = 1 }
      END {
        for (i = 1; i <= n_order; i++) {
          p = order[i]
          if (p != "default" && has_sso[p] && has_id[p] && has_role[p]) {
            print p
          }
        }
      }
    ' "$TS_AWS_CONFIG"
  )

  local _managed _unmanaged _out
  _managed="$(_make_temp)"
  _unmanaged="$(_make_temp)"
  _out="$(_make_temp)"

  if [[ ${#_FOUND[@]} -gt 0 ]]; then
    echo "⚡ Profiles detected for migration:"
    printf '    \u2022 %s\n' "${_FOUND[@]}"

    local _names
    _names="$(printf '%s\n' "${_FOUND[@]}")"

    # Line-by-line INI section tracking (CRLF-safe, works without blank lines).
    # Pass names via ENVIRON so awk does not interpret backslash escapes.
    _TS_NAMES="$_names" awk '
      BEGIN { n = split(ENVIRON["_TS_NAMES"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") w[a[i]] = 1; keep = 0 }
      { sub(/\r$/, "") }
      /^\[/ {
        keep = 0
        if ($0 ~ /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          p = $0; sub(/^\[profile[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
          keep = (p in w)
        } else if ($0 ~ /^\[sso-session[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          p = $0; sub(/^\[sso-session[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
          keep = (p in w)
        }
      }
      keep { print }
    ' "$TS_AWS_CONFIG" > "$_managed"

    # Pass names via ENVIRON so awk does not interpret backslash escapes.
    _TS_NAMES="$_names" awk '
      BEGIN { n = split(ENVIRON["_TS_NAMES"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") w[a[i]] = 1; skip = 0 }
      { sub(/\r$/, "") }
      /^\[/ {
        skip = 0
        if ($0 ~ /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          p = $0; sub(/^\[profile[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
          skip = (p in w)
        } else if ($0 ~ /^\[sso-session[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
          p = $0; sub(/^\[sso-session[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
          skip = (p in w)
        }
      }
      !skip { print }
    ' "$TS_AWS_CONFIG" \
    | awk 'BEGIN{blank=0} /^[[:space:]]*$/{if(blank<1){blank++;print}; next} {blank=0; print}' \
    > "$_unmanaged"
  else
    awk '{ sub(/\r$/, ""); print }' "$TS_AWS_CONFIG" > "$_unmanaged"
  fi

  if [[ -s "$_unmanaged" ]]; then
    cat "$_unmanaged" > "$_out"
    printf '\n' >> "$_out"
  fi
  printf '%s\n' "$TS_MARKER_BEGIN" >> "$_out"
  cat "$_managed" >> "$_out"
  printf '%s\n' "$TS_MARKER_END" >> "$_out"

  ts_atomic_write_file "$TS_AWS_CONFIG" "$_out" 0600
}

ensure_managed_ssh() {
  mkdir -p -m 0700 "$(dirname -- "$TS_SSH_CONFIG")"
  if [[ ! -f "$TS_SSH_CONFIG" ]]; then
    install -m 0600 /dev/null "$TS_SSH_CONFIG"
  fi
  grep -qF "$TS_MARKER_BEGIN" "$TS_SSH_CONFIG" 2>/dev/null && return 0

  echo "⚡ Initializing managed block in ${TS_SSH_CONFIG}..."
  ts_backup_file "$TS_SSH_CONFIG" 0600

  local _managed _unmanaged _out
  _managed="$(_make_temp)"
  _unmanaged="$(_make_temp)"
  _out="$(_make_temp)"

  # Stateful Host-boundary splitter: moves ONLY Host blocks whose ProxyCommand
  # invokes `ssm start-session` into _managed, leaving all other Host/Match
  # blocks and comments verbatim in _unmanaged (even with no blank lines).
  awk -v mf="$_managed" -v uf="$_unmanaged" '
    function is_ssm_block(lines, count,   i, line) {
      for (i = 1; i <= count; i++) {
        line = lines[i]
        if (line ~ /^[[:space:]]*[Pp][Rr][Oo][Xx][Yy][Cc][Oo][Mm][Mm][Aa][Nn][Dd][[:space:]]/ && line ~ /ssm[[:space:]]+start-session/) {
          return 1
        }
      }
      return 0
    }
    function emit_lines(arr, count, dest,   i) {
      for (i = 1; i <= count; i++) {
        print arr[i] >> dest
      }
    }
    function flush_host(add_blank_if_managed) {
      if (blk_len == 0) return
      if (is_ssm_block(blk, blk_len)) {
        emit_lines(blk, blk_len, mf)
        if (add_blank_if_managed) print "" >> mf
      } else {
        emit_lines(blk, blk_len, uf)
      }
      blk_len = 0
      delete blk
    }
    {
      sub(/\r$/, "")
      if ($0 ~ /^[[:space:]]*$/) {
        if (in_host) {
          for (i = 1; i <= trail_len; i++) blk[++blk_len] = trail[i]
          trail_len = 0; delete trail
          blk[++blk_len] = $0
          flush_host(0)
          in_host = 0
        } else {
          emit_lines(pre, pre_len, uf)
          pre_len = 0; delete pre
          print $0 >> uf
        }
        next
      }
      if ($0 ~ /^[[:space:]]*#/) {
        if (in_host) {
          trail[++trail_len] = $0
        } else {
          pre[++pre_len] = $0
        }
        next
      }
      if ($0 ~ /^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+/) {
        if (in_host) {
          flush_host(1)
          for (i = 1; i <= trail_len; i++) pre[++pre_len] = trail[i]
          trail_len = 0; delete trail
        }
        for (i = 1; i <= pre_len; i++) blk[++blk_len] = pre[i]
        pre_len = 0; delete pre
        blk[++blk_len] = $0
        in_host = 1
        next
      }
      if ($0 ~ /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]+/) {
        if (in_host) {
          flush_host(1)
          for (i = 1; i <= trail_len; i++) pre[++pre_len] = trail[i]
          trail_len = 0; delete trail
          in_host = 0
        }
        emit_lines(pre, pre_len, uf)
        pre_len = 0; delete pre
        print $0 >> uf
        next
      }
      if (in_host) {
        for (i = 1; i <= trail_len; i++) blk[++blk_len] = trail[i]
        trail_len = 0; delete trail
        blk[++blk_len] = $0
      } else {
        emit_lines(pre, pre_len, uf)
        pre_len = 0; delete pre
        print $0 >> uf
      }
    }
    END {
      if (in_host) {
        flush_host(1)
        emit_lines(trail, trail_len, uf)
      } else {
        emit_lines(pre, pre_len, uf)
      }
    }
  ' "$TS_SSH_CONFIG"

  if [[ -s "$_managed" ]]; then
    echo "  SSH host entries detected for migration:"
    awk '/^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+/ { print "    \u2022", $2 }' "$_managed"
  fi

  if grep -q '^Host \* !i-\*' "$_unmanaged"; then
    awk -v b="$TS_MARKER_BEGIN" -v e="$TS_MARKER_END" -v mf="$_managed" '
      !inserted && /^Host \* !i-\*/ {
        print b
        while ((getline l < mf) > 0) print l
        close(mf)
        print e
        print ""
        inserted = 1
      }
      { print }
    ' "$_unmanaged" > "$_out"
  else
    if [[ -s "$_unmanaged" ]]; then
      cat "$_unmanaged" > "$_out"
      printf '\n' >> "$_out"
    fi
    printf '%s\n' "$TS_MARKER_BEGIN" >> "$_out"
    cat "$_managed" >> "$_out"
    printf '%s\n' "$TS_MARKER_END" >> "$_out"
  fi

  ts_atomic_write_file "$TS_SSH_CONFIG" "$_out" 0600
}

# ── usage ────────────────────────────────────────────────────────────────────

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [options]
       $(basename "$0") [-h|--help]

Commands:
  add     Add a new Teamspace profile to ~/.aws/config and ~/.ssh/config
  sync    Re-query instances and update SSH hosts for a profile
  delete  Remove an existing Teamspace profile from both config files
  show    List existing Teamspace profiles (or a single profile with -p)

Run '$(basename "$0") <command> --help' for command-specific options.
EOF
}

usage_add() {
  cat <<EOF
Usage: $(basename "$0") add [options]

Options:
  -p, --profile <name>          AWS profile / SSO session name
  -a, --account-id <12-digits>  AWS Account ID (12 digits)
  -i, --instance <id>           EC2 instance ID (repeatable, e.g. i-0123456789abcdef0)
      --all-instances           Select all discovered EC2 instances non-interactively
  -r, --region <region>         AWS region (default: ${DEFAULT_REGION})
      --role <role>             AWS SSO role name (default: ${DEFAULT_ROLE})
      --sso-url <url>           AWS SSO start URL (default: ${DEFAULT_SSO_URL})
      --no-sso-login            Skip AWS SSO session check / login
  -h, --help                    Show this help
EOF
}

usage_sync() {
  cat <<EOF
Usage: $(basename "$0") sync [-p|--profile <name>] [-h|--help]

Options:
  -p, --profile <name>  Profile name to sync
  -h, --help            Show this help
EOF
}

usage_delete() {
  cat <<EOF
Usage: $(basename "$0") delete [-p|--profile <name>] [-y|--yes] [-h|--help]

Options:
  -p, --profile <name>  Profile name to delete
  -y, --yes             Skip interactive confirmation (required when stdin is not a TTY)
  -h, --help            Show this help
EOF
}

usage_show() {
  cat <<EOF
Usage: $(basename "$0") show [-p|--profile <name>] [-h|--help]

Options:
  -p, --profile <name>  Show only the specified profile
  -h, --help            Show this help
EOF
}

# ── add ───────────────────────────────────────────────────────────────────────

cmd_add() {
  local OPT_PROFILE=""
  local OPT_ACCOUNT_ID=""
  local OPT_REGION="$DEFAULT_REGION"
  local OPT_ROLE="$DEFAULT_ROLE"
  local OPT_SSO_URL="$DEFAULT_SSO_URL"
  local OPT_ALL_INSTANCES=false
  local OPT_NO_SSO_LOGIN=false
  local -a OPT_INSTANCES=()

  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--profile)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_PROFILE="$2"; shift 2 ;;
      -a|--account-id)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_ACCOUNT_ID="$2"; shift 2 ;;
      -i|--instance)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_INSTANCES+=("$2"); shift 2 ;;
      --all-instances)
        OPT_ALL_INSTANCES=true; shift ;;
      -r|--region)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_REGION="$2"; shift 2 ;;
      --role)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_ROLE="$2"; shift 2 ;;
      --sso-url)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_SSO_URL="$2"; shift 2 ;;
      --no-sso-login)
        OPT_NO_SSO_LOGIN=true; shift ;;
      -h|--help)
        usage_add; return 0 ;;
      *)
        ts_die "Unknown option for 'add': $1 (use 'add --help' for usage)" ;;
    esac
  done

  if $OPT_ALL_INSTANCES && [[ ${#OPT_INSTANCES[@]} -gt 0 ]]; then
    ts_die "Cannot combine --all-instances with -i/--instance."
  fi

  # Validate all provided options BEFORE touching any config file.
  if [[ -n "$OPT_PROFILE" ]]; then
    ts_validate_profile_name "$OPT_PROFILE" \
      || ts_die "Invalid profile name '${OPT_PROFILE}'. Allowed characters: A-Za-z0-9._-"
  fi
  if [[ -n "$OPT_ACCOUNT_ID" ]]; then
    ts_validate_account_id "$OPT_ACCOUNT_ID" \
      || ts_die "Invalid AWS Account ID '${OPT_ACCOUNT_ID}'. Expected 12 digits."
  fi
  local _inst
  for _inst in "${OPT_INSTANCES[@]+"${OPT_INSTANCES[@]}"}"; do
    ts_validate_instance_id "$_inst" \
      || ts_die "Invalid EC2 instance ID '${_inst}'. Expected format: i-<hex>."
  done
  [[ "$OPT_REGION" =~ ^[a-z0-9-]+$ ]] \
    || ts_die "Invalid AWS region '${OPT_REGION}'."
  [[ -n "$OPT_ROLE" && "$OPT_ROLE" != *$'\n'* && "$OPT_ROLE" != *$'\r'* ]] \
    || ts_die "Invalid AWS SSO role '${OPT_ROLE}'."
  [[ "$OPT_SSO_URL" =~ ^https?://[^[:space:]]+$ ]] \
    || ts_die "Invalid AWS SSO start URL '${OPT_SSO_URL}'."

  if [[ ${#OPT_INSTANCES[@]} -eq 0 ]]; then
    check_aws_dependencies
  fi

  local PROFILE_NAME="$OPT_PROFILE"
  local ACCOUNT_ID="$OPT_ACCOUNT_ID"

  if [[ ! -t 0 ]]; then
    [[ -n "$PROFILE_NAME" ]] || ts_die "Missing required option -p/--profile in non-interactive mode."
    [[ -n "$ACCOUNT_ID" ]] || ts_die "Missing required option -a/--account-id in non-interactive mode."
    if ! $OPT_ALL_INSTANCES && [[ ${#OPT_INSTANCES[@]} -eq 0 ]]; then
      ts_die "Specify -i/--instance or --all-instances in non-interactive mode."
    fi
  fi

  ensure_managed_aws
  ensure_managed_ssh
  echo "=== Add new Teamspace profile ==="

  if [[ -z "$PROFILE_NAME" ]]; then
    read -rp "❯ Profile name (sso_session): " PROFILE_NAME
    ts_validate_profile_name "$PROFILE_NAME" \
      || ts_die "Invalid profile name '${PROFILE_NAME}'. Allowed characters: A-Za-z0-9._-"
  fi

  if _profile_exists_in_managed "$PROFILE_NAME"; then
    ts_die "Profile '${PROFILE_NAME}' already exists."
  fi

  if [[ -z "$ACCOUNT_ID" ]]; then
    read -rp "❯ SSO Account ID (sso_account_id): " ACCOUNT_ID
    ts_validate_account_id "$ACCOUNT_ID" \
      || ts_die "Invalid AWS Account ID '${ACCOUNT_ID}'. Expected 12 digits."
  fi

  # ── backup both config files upfront & snapshot AWS config for rollback ──
  ts_backup_file "$TS_AWS_CONFIG" 0600
  ts_backup_file "$TS_SSH_CONFIG" 0600

  _ROLLBACK_AWS_SNAPSHOT="$(_make_temp)"
  cp "$TS_AWS_CONFIG" "$_ROLLBACK_AWS_SNAPSHOT"

  # ── .aws/config (managed block) ──────────────────────────────────────────
  local _aws_tmp
  _aws_tmp="$(_make_temp)"
  ts_managed_extract "$TS_AWS_CONFIG" > "$_aws_tmp"
  cat >> "$_aws_tmp" <<EOF

[profile ${PROFILE_NAME}]
sso_session = ${PROFILE_NAME}
sso_account_id = ${ACCOUNT_ID}
sso_role_name = ${OPT_ROLE}
region = ${OPT_REGION}
[sso-session ${PROFILE_NAME}]
sso_start_url = ${OPT_SSO_URL}
sso_region = ${OPT_REGION}
sso_registration_scopes = sso:account:access
EOF
  ts_managed_replace "$TS_AWS_CONFIG" "$_aws_tmp" 0600

  echo "✅ AWS profile '${PROFILE_NAME}' added to ${TS_AWS_CONFIG}."

  # ── select EC2 instances ─────────────────────────────────────────────────
  local -a SELECTED_IDS=()
  local -a SELECTED_NAMES=()

  if [[ ${#OPT_INSTANCES[@]} -gt 0 ]]; then
    for _inst in "${OPT_INSTANCES[@]}"; do
      SELECTED_IDS+=("$_inst")
      SELECTED_NAMES+=("$PROFILE_NAME")
    done
  else
    local sso_ok=true
    if ! $OPT_NO_SSO_LOGIN; then
      if $OPT_ALL_INSTANCES; then
        ts_ensure_sso_session "$PROFILE_NAME"
      else
        if ! ( ts_ensure_sso_session "$PROFILE_NAME" ); then
          ts_warn "AWS SSO login failed."
          sso_ok=false
        fi
      fi
    fi

    if $sso_ok; then
      echo "🔍 Querying EC2 instances..."
      local RAW_INSTANCES="" ec2_rc=0
      if $OPT_ALL_INSTANCES; then
        RAW_INSTANCES="$(ts_list_ec2_instances "$PROFILE_NAME" "$OPT_REGION")" \
          || ts_die "Failed to query EC2 instances for profile '${PROFILE_NAME}'."
      else
        RAW_INSTANCES="$(ts_list_ec2_instances "$PROFILE_NAME" "$OPT_REGION")" || ec2_rc=$?
        if (( ec2_rc != 0 )); then
          ts_warn "Failed to query EC2 instances for profile '${PROFILE_NAME}'."
          RAW_INSTANCES=""
        fi
      fi

      _parse_ec2_lines_to_entries "$RAW_INSTANCES"

      if [[ ${#_EC2_IDS[@]} -gt 0 ]]; then
        if $OPT_ALL_INSTANCES; then
          local i
          for i in "${!_EC2_IDS[@]}"; do
            SELECTED_IDS+=("${_EC2_IDS[$i]}")
            SELECTED_NAMES+=("${_EC2_NAMES[$i]:-$PROFILE_NAME}")
          done
        else
          echo "Select instances to add (space-separated numbers, 'all', or 0 to enter manually):"
          local i
          for i in "${!_EC2_IDS[@]}"; do
            if [[ -n "${_EC2_NAMES[$i]}" ]]; then
              printf "  %d) %s  (%s)\n" "$((i + 1))" "${_EC2_IDS[$i]}" "${_EC2_NAMES[$i]}"
            else
              printf "  %d) %s\n" "$((i + 1))" "${_EC2_IDS[$i]}"
            fi
          done
          echo "  0) Enter manually"
          local SEL=""
          read -rp "❯ Enter selection: " SEL

          if [[ "$SEL" == "all" ]]; then
            for i in "${!_EC2_IDS[@]}"; do
              SELECTED_IDS+=("${_EC2_IDS[$i]}")
              SELECTED_NAMES+=("${_EC2_NAMES[$i]:-$PROFILE_NAME}")
            done
          elif [[ "$SEL" != "0" ]]; then
            local num _idx
            local -a _nums=()
            read -r -a _nums <<<"$SEL"
            for num in "${_nums[@]+"${_nums[@]}"}"; do
              [[ "$num" =~ ^[0-9]+$ ]] || { ts_warn "Skipping invalid selection: $num"; continue; }
              _idx=$((10#$num - 1))
              [[ "$_idx" -ge 0 && "$_idx" -lt ${#_EC2_IDS[@]} ]] || { ts_warn "$num out of range, skipping."; continue; }
              SELECTED_IDS+=("${_EC2_IDS[$_idx]}")
              SELECTED_NAMES+=("${_EC2_NAMES[$_idx]:-$PROFILE_NAME}")
            done
          fi
        fi
      elif $OPT_ALL_INSTANCES; then
        ts_die "No EC2 instances found for profile '${PROFILE_NAME}'."
      else
        ts_warn "No EC2 instances found for profile '${PROFILE_NAME}'."
      fi
    fi

    # Manual entry fallback (interactive only)
    if [[ ${#SELECTED_IDS[@]} -eq 0 ]]; then
      [[ -t 0 ]] || ts_die "No EC2 instances selected in non-interactive mode."
      local _manual_id=""
      read -rp "❯ EC2 Instance ID (e.g. i-0abc123def456): " _manual_id
      ts_validate_instance_id "$_manual_id" \
        || ts_die "Invalid EC2 instance ID '${_manual_id}'. Expected format: i-<hex>."
      SELECTED_IDS+=("$_manual_id")
      SELECTED_NAMES+=("$PROFILE_NAME")
    fi
  fi

  # ── .ssh/config (managed block) ──────────────────────────────────────────
  local _ssh_tmp
  _ssh_tmp="$(_make_temp)"
  ts_managed_extract "$TS_SSH_CONFIG" > "$_ssh_tmp"
  local i
  for i in "${!SELECTED_IDS[@]}"; do
    ts_format_ssh_host_block "${SELECTED_IDS[$i]}" "${SELECTED_NAMES[$i]}" "$PROFILE_NAME" >> "$_ssh_tmp"
  done
  ts_managed_replace "$TS_SSH_CONFIG" "$_ssh_tmp" 0600

  # Both configs succeeded; disarm AWS rollback snapshot.
  _ROLLBACK_AWS_SNAPSHOT=""

  echo "✅ SSH hosts added to ${TS_SSH_CONFIG}:"
  for i in "${!SELECTED_IDS[@]}"; do
    if [[ "${SELECTED_NAMES[$i]}" != "$PROFILE_NAME" ]]; then
      printf "   • %s  (%s)\n" "${SELECTED_IDS[$i]}" "${SELECTED_NAMES[$i]}"
    else
      printf "   • %s\n" "${SELECTED_IDS[$i]}"
    fi
  done
}

# ── show ─────────────────────────────────────────────────────────────────────

cmd_show() {
  local OPT_PROFILE=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--profile)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_PROFILE="$2"; shift 2 ;;
      -h|--help)
        usage_show; return 0 ;;
      *)
        ts_die "Unknown option for 'show': $1 (use 'show --help' for usage)" ;;
    esac
  done

  if [[ -n "$OPT_PROFILE" ]]; then
    ts_validate_profile_name "$OPT_PROFILE" \
      || ts_die "Invalid profile name '${OPT_PROFILE}'."
  fi

  ensure_managed_aws
  ensure_managed_ssh
  echo "=== Existing Teamspace profiles ==="

  local _raw_profiles
  _raw_profiles="$(ts_list_managed_profiles "$TS_AWS_CONFIG")"
  local -a PROFILES=()
  if [[ -n "$_raw_profiles" ]]; then
    mapfile -t PROFILES <<<"$_raw_profiles"
  fi

  if [[ -n "$OPT_PROFILE" ]]; then
    if ! _profile_exists_in_managed "$OPT_PROFILE"; then
      ts_die "Profile '${OPT_PROFILE}' not found in ${TS_AWS_CONFIG}."
    fi
    PROFILES=("$OPT_PROFILE")
  fi

  if [[ ${#PROFILES[@]} -eq 0 ]]; then
    echo "⚠️ No Teamspace profiles found."
    return 0
  fi

  local PROFILE ACCOUNT_ID _hl _hid _hlabel _item _instance_summary _raw_hosts
  local -a _host_lines=()
  for PROFILE in "${PROFILES[@]}"; do
    ACCOUNT_ID="$(ts_extract_aws_profile_field "$PROFILE" "sso_account_id" "$TS_AWS_CONFIG")"
    _raw_hosts="$(ts_extract_ssh_hosts_for_profile "$PROFILE" "$TS_SSH_CONFIG")"
    _host_lines=()
    if [[ -n "$_raw_hosts" ]]; then
      mapfile -t _host_lines <<<"$_raw_hosts"
    fi
    _instance_summary=""
    for _hl in "${_host_lines[@]+"${_host_lines[@]}"}"; do
      [[ -z "$_hl" ]] && continue
      IFS=$'\t' read -r _hid _hlabel <<<"$_hl"
      if [[ -n "$_hlabel" && "$_hlabel" != "$PROFILE" ]]; then
        _item="${_hid} (${_hlabel})"
      else
        _item="${_hid}"
      fi
      _instance_summary="${_instance_summary:+${_instance_summary}, }${_item}"
    done
    echo "  Profile:     ${PROFILE}"
    echo "  Account ID:  ${ACCOUNT_ID:-n/a}"
    echo "  Instance ID: ${_instance_summary:-n/a}"
    echo
  done
}

# ── sync ─────────────────────────────────────────────────────────────────────

cmd_sync() {
  local OPT_PROFILE=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--profile)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_PROFILE="$2"; shift 2 ;;
      -h|--help)
        usage_sync; return 0 ;;
      *)
        ts_die "Unknown option for 'sync': $1 (use 'sync --help' for usage)" ;;
    esac
  done

  if [[ -n "$OPT_PROFILE" ]]; then
    ts_validate_profile_name "$OPT_PROFILE" \
      || ts_die "Invalid profile name '${OPT_PROFILE}'."
  fi

  check_aws_dependencies
  ensure_managed_aws
  ensure_managed_ssh
  echo "=== Sync Teamspace instances ==="

  local _raw_profiles
  _raw_profiles="$(ts_list_managed_profiles "$TS_AWS_CONFIG")"
  local -a PROFILES=()
  if [[ -n "$_raw_profiles" ]]; then
    mapfile -t PROFILES <<<"$_raw_profiles"
  fi

  if [[ ${#PROFILES[@]} -eq 0 ]]; then
    if [[ -n "$OPT_PROFILE" ]]; then
      ts_die "Profile '${OPT_PROFILE}' not found in ${TS_AWS_CONFIG}."
    fi
    echo "⚠️ No Teamspace profiles found."
    return 0
  fi

  local PROFILE_NAME=""
  if [[ -n "$OPT_PROFILE" ]]; then
    if ! _profile_exists_in_managed "$OPT_PROFILE"; then
      ts_die "Profile '${OPT_PROFILE}' not found in ${TS_AWS_CONFIG}."
    fi
    PROFILE_NAME="$OPT_PROFILE"
  else
    [[ -t 0 ]] || ts_die "Missing required option -p/--profile in non-interactive mode."
    echo "❯ Select a profile to sync:"
    local i CURRENT
    for i in "${!PROFILES[@]}"; do
      CURRENT="$(ts_extract_ssh_hosts_for_profile "${PROFILES[$i]}" "$TS_SSH_CONFIG" | cut -f1 | paste -sd ' ' -)"
      printf "  %d) %-30s [current: %s]\n" "$((i + 1))" "${PROFILES[$i]}" "${CURRENT:-none}"
    done

    local SELECTION="" INDEX
    read -rp "❯ Enter number: " SELECTION
    [[ "$SELECTION" =~ ^[0-9]+$ ]] || ts_die "Invalid selection."
    INDEX=$((10#$SELECTION - 1))
    [[ "$INDEX" -ge 0 && "$INDEX" -lt ${#PROFILES[@]} ]] || ts_die "Selection out of range."
    PROFILE_NAME="${PROFILES[$INDEX]}"
  fi

  # ── SSO session + EC2 query ──────────────────────────────────────────────
  ts_ensure_sso_session "$PROFILE_NAME"

  local _prof_region=""
  _prof_region="$(ts_extract_aws_profile_field "$PROFILE_NAME" "region" "$TS_AWS_CONFIG")"

  echo "🔍 Querying EC2 instances..."
  local RAW_INSTANCES=""
  RAW_INSTANCES="$(ts_list_ec2_instances "$PROFILE_NAME" "$_prof_region")" \
    || ts_die "Failed to query EC2 instances for profile '${PROFILE_NAME}'."

  _parse_ec2_lines_to_entries "$RAW_INSTANCES"

  if [[ ${#_EC2_IDS[@]} -eq 0 ]]; then
    echo "⚠️ No EC2 instances found for profile '${PROFILE_NAME}'. SSH config unchanged."
    return 0
  fi

  echo "✅ Instances found:"
  local i
  for i in "${!_EC2_IDS[@]}"; do
    if [[ -n "${_EC2_NAMES[$i]}" ]]; then
      printf "  • %s  (%s)\n" "${_EC2_IDS[$i]}" "${_EC2_NAMES[$i]}"
    else
      printf "  • %s\n" "${_EC2_IDS[$i]}"
    fi
  done

  # ── .ssh/config (managed block) ──────────────────────────────────────────
  ts_backup_file "$TS_SSH_CONFIG" 0600

  local _ssh_tmp
  _ssh_tmp="$(_make_temp)"
  ts_managed_extract "$TS_SSH_CONFIG" \
    | ts_filter_ssh_blocks_without_profile "$PROFILE_NAME" > "$_ssh_tmp"

  for i in "${!_EC2_IDS[@]}"; do
    ts_format_ssh_host_block "${_EC2_IDS[$i]}" "${_EC2_NAMES[$i]:-$PROFILE_NAME}" "$PROFILE_NAME" >> "$_ssh_tmp"
  done

  ts_managed_replace "$TS_SSH_CONFIG" "$_ssh_tmp" 0600

  echo "✅ SSH config synced for profile '${PROFILE_NAME}'."
}

# ── delete ────────────────────────────────────────────────────────────────────

cmd_delete() {
  local OPT_PROFILE=""
  local OPT_YES=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -p|--profile)
        [[ $# -ge 2 ]] || ts_die "Option $1 requires an argument."
        OPT_PROFILE="$2"; shift 2 ;;
      -y|--yes)
        OPT_YES=true; shift ;;
      -h|--help)
        usage_delete; return 0 ;;
      *)
        ts_die "Unknown option for 'delete': $1 (use 'delete --help' for usage)" ;;
    esac
  done

  if [[ -n "$OPT_PROFILE" ]]; then
    ts_validate_profile_name "$OPT_PROFILE" \
      || ts_die "Invalid profile name '${OPT_PROFILE}'."
  fi

  ensure_managed_aws
  ensure_managed_ssh
  echo "=== Delete Teamspace profile ==="

  local _raw_profiles
  _raw_profiles="$(ts_list_managed_profiles "$TS_AWS_CONFIG")"
  local -a PROFILES=()
  if [[ -n "$_raw_profiles" ]]; then
    mapfile -t PROFILES <<<"$_raw_profiles"
  fi

  if [[ ${#PROFILES[@]} -eq 0 ]]; then
    if [[ -n "$OPT_PROFILE" ]]; then
      ts_die "Profile '${OPT_PROFILE}' not found in ${TS_AWS_CONFIG}."
    fi
    echo "⚠️ No removable profiles found in ${TS_AWS_CONFIG}."
    return 0
  fi

  local PROFILE_NAME=""
  if [[ -n "$OPT_PROFILE" ]]; then
    if ! _profile_exists_in_managed "$OPT_PROFILE"; then
      ts_die "Profile '${OPT_PROFILE}' not found in ${TS_AWS_CONFIG}."
    fi
    PROFILE_NAME="$OPT_PROFILE"
  else
    [[ -t 0 ]] || ts_die "Missing required option -p/--profile in non-interactive mode."
    echo "❯ Select a profile to delete:"
    local i
    for i in "${!PROFILES[@]}"; do
      echo "  $((i + 1))) ${PROFILES[$i]}"
    done

    local SELECTION="" INDEX
    read -rp "❯ Enter number: " SELECTION
    [[ "$SELECTION" =~ ^[0-9]+$ ]] || ts_die "Invalid selection."
    INDEX=$((10#$SELECTION - 1))
    [[ "$INDEX" -ge 0 && "$INDEX" -lt ${#PROFILES[@]} ]] || ts_die "Selection out of range."
    PROFILE_NAME="${PROFILES[$INDEX]}"
  fi

  if ! $OPT_YES; then
    if [[ ! -t 0 ]]; then
      ts_die "Refusing to delete profile '${PROFILE_NAME}' non-interactively without -y/--yes."
    fi
    local CONFIRM=""
    read -rp "❯ Delete profile '${PROFILE_NAME}'? [y/N] " CONFIRM
    [[ "${CONFIRM,,}" == "y" ]] || { echo "Aborted."; return 0; }
  fi

  # ── backup both config files upfront ─────────────────────────────────────
  ts_backup_file "$TS_AWS_CONFIG" 0600
  ts_backup_file "$TS_SSH_CONFIG" 0600

  # Restore ~/.aws/config if the SSH step fails (see _cleanup).
  _ROLLBACK_AWS_SNAPSHOT="$(_make_temp)"
  cp "$TS_AWS_CONFIG" "$_ROLLBACK_AWS_SNAPSHOT"

  # ── .aws/config (managed block) ──────────────────────────────────────────
  local _aws_tmp
  _aws_tmp="$(_make_temp)"
  ts_managed_extract "$TS_AWS_CONFIG" | awk -v name="$PROFILE_NAME" '
    { sub(/\r$/, "") }
    /^\[/ {
      skip = 0
      if ($0 ~ /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
        p = $0; sub(/^\[profile[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
        skip = (p == name)
      } else if ($0 ~ /^\[sso-session[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
        p = $0; sub(/^\[sso-session[[:space:]]+/, "", p); sub(/\][[:space:]]*$/, "", p)
        skip = (p == name)
      }
    }
    !skip { print }
  ' | awk 'BEGIN{blank=0} /^[[:space:]]*$/{if(blank<1){blank++;print}; next} {blank=0; print}' \
  > "$_aws_tmp"
  ts_managed_replace "$TS_AWS_CONFIG" "$_aws_tmp" 0600

  echo "✅ AWS profile '${PROFILE_NAME}' removed from ${TS_AWS_CONFIG}."

  # ── .ssh/config (managed block) ──────────────────────────────────────────
  local _existing_hosts=""
  _existing_hosts="$(ts_extract_ssh_hosts_for_profile "$PROFILE_NAME" "$TS_SSH_CONFIG")"
  if [[ -n "$_existing_hosts" ]]; then
    local _ssh_tmp
    _ssh_tmp="$(_make_temp)"
    ts_managed_extract "$TS_SSH_CONFIG" \
      | ts_filter_ssh_blocks_without_profile "$PROFILE_NAME" > "$_ssh_tmp"
    ts_managed_replace "$TS_SSH_CONFIG" "$_ssh_tmp" 0600
    echo "✅ SSH host entry for profile '${PROFILE_NAME}' removed from ${TS_SSH_CONFIG}."
  else
    echo "⚠️ No SSH host entry found for profile '${PROFILE_NAME}' — skipping SSH config."
  fi

  _ROLLBACK_AWS_SNAPSHOT=""
}

# ── main ──────────────────────────────────────────────────────────────────────

SUBCMD="${1:-}"
case "$SUBCMD" in
  add)             shift; cmd_add "$@" ;;
  delete)          shift; cmd_delete "$@" ;;
  show)            shift; cmd_show "$@" ;;
  sync)            shift; cmd_sync "$@" ;;
  -h|--help|help)  usage; exit 0 ;;
  "")
    if [[ ! -t 0 ]]; then
      usage >&2
      exit 1
    fi
    echo "What would you like to do?"
    echo "  1) Add a new Teamspace profile"
    echo "  2) Delete an existing Teamspace profile"
    echo "  3) Show existing Teamspace profiles"
    echo "  4) Sync instance for a Teamspace profile"
    read -rp "❯ Enter choice [1/2/3/4]: " CHOICE
    case "$CHOICE" in
      1) cmd_add ;;
      2) cmd_delete ;;
      3) cmd_show ;;
      4) cmd_sync ;;
      *) usage >&2; exit 1 ;;
    esac
    ;;
  *)
    ts_die "Unknown subcommand: ${SUBCMD} (use --help for usage)"
    ;;
esac
