# Shared helpers for Teamspace scripts (intended to be sourced, not executed).
# shellcheck shell=bash

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  echo "❌ $(basename "$0") is a shared library and should be sourced, not executed directly." >&2
  exit 1
fi

[[ -n "${_TEAMSPACE_COMMON_LOADED:-}" ]] && return 0
readonly _TEAMSPACE_COMMON_LOADED=1

TS_AWS_CONFIG="${TS_AWS_CONFIG:-${HOME}/.aws/config}"
TS_SSH_CONFIG="${TS_SSH_CONFIG:-${HOME}/.ssh/config}"
TS_MARKER_BEGIN="# BEGIN TEAMSPACE MANAGED"
TS_MARKER_END="# END TEAMSPACE MANAGED"

ts_die() {
  echo "❌ $*" >&2
  exit 1
}

ts_warn() {
  echo "⚠️  $*" >&2
}

ts_require_cmd() {
  local cmd="$1"
  local hint="${2:-}"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    if [[ -n "$hint" ]]; then
      ts_die "Required command '$cmd' not found in PATH. $hint"
    else
      ts_die "Required command '$cmd' not found in PATH."
    fi
  fi
}

# Normalize a split-DNS domain (e.g. "*.boehringer.com", ".boehringer.com", "~boehringer.com")
# into a bare domain name ("boehringer.com") and validate its characters.
ts_normalize_split_domain() {
  local d="$1"
  d="${d#"${d%%[![:space:]]*}"}"
  d="${d%"${d##*[![:space:]]}"}"
  d="${d#\*}"
  d="${d#~}"
  d="${d#.}"
  d="${d%.}"
  d="${d,,}"

  if [[ ! "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ || "$d" == *".."* ]]; then
    return 1
  fi
  printf '%s\n' "$d"
}

ts_validate_port() {
  local port="${1:-}"
  [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 ))
}

ts_validate_ipv4() {
  local ip="${1:-}"
  [[ "$ip" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
  local o1=$((10#${BASH_REMATCH[1]}))
  local o2=$((10#${BASH_REMATCH[2]}))
  local o3=$((10#${BASH_REMATCH[3]}))
  local o4=$((10#${BASH_REMATCH[4]}))
  (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 ))
}

ts_validate_cidr() {
  local cidr="${1:-}"
  [[ "$cidr" == */* ]] || return 1
  local ip="${cidr%/*}"
  local prefix="${cidr#*/}"
  ts_validate_ipv4 "$ip" || return 1
  [[ "$prefix" =~ ^[0-9]{1,2}$ ]] && (( 10#$prefix >= 0 && 10#$prefix <= 32 ))
}

ts_validate_hostname() {
  local host="${1:-}"
  [[ -n "$host" && ${#host} -le 253 ]] || return 1
  if ts_validate_ipv4 "$host"; then
    return 0
  fi
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$host" != *".."* ]]
}

ts_validate_profile_name() {
  local name="${1:-}"
  [[ -n "$name" && "$name" =~ ^[A-Za-z0-9._-]+$ ]]
}

ts_validate_account_id() {
  local id="${1:-}"
  [[ "$id" =~ ^[0-9]{12}$ ]]
}

ts_validate_instance_id() {
  local id="${1:-}"
  [[ "$id" =~ ^i-[a-f0-9]{8,17}$ ]]
}

# ---------------------------------------------------------------------------
# Atomic config I/O, backups, managed-block editing, and stateful SSH/INI helpers
# ---------------------------------------------------------------------------
ts_atomic_write_file() {
  local target="$1"
  local src_file="$2"
  local mode="${3:-0600}"
  local dir base tmp
  target="$(readlink -f -- "$target")"
  dir="$(dirname -- "$target")"
  base="$(basename -- "$target")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.${base}.XXXXXX")"
  if ! cat "$src_file" > "$tmp" || ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$target"; then
    rm -f "$tmp"
    return 1
  fi
}

ts_backup_file() {
  local file="$1"
  local mode="${2:-0600}"
  [[ -f "$file" ]] || return 0
  install -m "$mode" "$file" "${file}.bak"
}

ts_managed_extract() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  local rc=0
  awk -v b="$TS_MARKER_BEGIN" -v e="$TS_MARKER_END" '
    { sub(/\r$/, "") }
    $0 == b {
      if (in_block || found_begin) { bad = 1; exit 1 }
      in_block = 1
      found_begin = 1
      next
    }
    $0 == e {
      if (!in_block) { bad = 1; exit 1 }
      in_block = 0
      found_end = 1
      next
    }
    in_block { buf[++n] = $0 }
    END {
      if (bad || (found_begin && !found_end)) { exit 1 }
      for (i = 1; i <= n; i++) {
        print buf[i]
      }
    }
  ' "$file" || rc=$?
  if (( rc != 0 )); then
    echo "❌ Malformed managed block markers in $file" >&2
    return 1
  fi
}

ts_managed_replace() {
  local file="$1"
  local content_file="$2"
  local mode="${3:-0600}"
  if [[ ! -r "$content_file" || -d "$content_file" ]]; then
    echo "❌ Content file is missing or unreadable: $content_file" >&2
    return 1
  fi
  local dir tmp rc=0
  file="$(readlink -f -- "$file")"
  dir="$(dirname -- "$file")"
  tmp="$(mktemp "${dir}/.$(basename -- "$file").XXXXXX")"
  awk -v b="$TS_MARKER_BEGIN" -v e="$TS_MARKER_END" -v cf="$content_file" '
    { sub(/\r$/, "") }
    $0 == b {
      if (found_begin) { bad = 1; exit 1 }
      found_begin = 1
      print
      while ((r = (getline l < cf)) > 0) {
        sub(/\r$/, "", l)
        print l
      }
      if (r < 0) { bad = 3; exit 3 }
      close(cf)
      skip = 1
      next
    }
    $0 == e {
      if (!skip) { bad = 1; exit 1 }
      skip = 0
      found_end = 1
      print
      next
    }
    !skip { print }
    END {
      if (bad) { exit bad }
      if (!found_begin || !found_end) { exit 1 }
    }
  ' "$file" > "$tmp" || rc=$?
  if (( rc != 0 )); then
    rm -f "$tmp"
    if (( rc == 3 )); then
      echo "❌ Failed to read content file: $content_file" >&2
    else
      echo "❌ Malformed or missing managed block markers in $file" >&2
    fi
    return 1
  fi
  if ! chmod "$mode" "$tmp" || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"
    return 1
  fi
}

ts_list_managed_profiles() {
  local aws_config="${1:-$TS_AWS_CONFIG}"
  [[ -f "$aws_config" ]] || return 0
  local block
  block="$(ts_managed_extract "$aws_config")" || return 1
  [[ -n "$block" ]] || return 0
  awk '
    /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/ {
      p = $0
      sub(/^\[profile[[:space:]]+/, "", p)
      sub(/\][[:space:]]*$/, "", p)
      print p
    }
  ' <<<"$block"
}

ts_extract_aws_profile_field() {
  local profile="$1"
  local field="$2"
  local aws_config="${3:-$TS_AWS_CONFIG}"
  [[ -f "$aws_config" ]] || return 0
  local block
  block="$(ts_managed_extract "$aws_config")" || return 1
  [[ -n "$block" ]] || return 0
  awk -v prof="$profile" -v fld="$field" '
    /^\[/ {
      in_sec = 0
      if ($0 ~ /^\[profile[[:space:]]+[^][:space:]]+\][[:space:]]*$/) {
        p = $0
        sub(/^\[profile[[:space:]]+/, "", p)
        sub(/\][[:space:]]*$/, "", p)
        in_sec = (p == prof)
      }
      next
    }
    in_sec {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (index(line, fld) == 1) {
        rest = substr(line, length(fld) + 1)
        if (rest ~ /^[[:space:]]*=/) {
          sub(/^[[:space:]]*=[[:space:]]*/, "", rest)
          sub(/[[:space:]]+$/, "", rest)
          print rest
          exit 0
        }
      }
    }
  ' <<<"$block"
}

ts_format_ssh_host_block() {
  local instance_id="$1"
  local label="$2"
  local profile="$3"
  label="${label//[[:cntrl:]]/ }"
  printf '# %s\nHost %s\n    HostName %s\n    User ec2-user\n    ProxyCommand aws --profile %s ssm start-session --target %%h --document-name AWS-StartSSHSession --parameters portNumber=%%p\n\n' \
    "$label" "$instance_id" "$instance_id" "$profile"
}

# Stateful Host-boundary filter reading stdin and printing every SSH block
# whose ProxyCommand does NOT target --profile <profile>. Safe even when
# adjacent Host blocks have no blank lines between them.
ts_filter_ssh_blocks_without_profile() {
  local profile="$1"
  awk -v target="$profile" '
    function block_matches_profile(lines, count,   i, line, p) {
      for (i = 1; i <= count; i++) {
        line = lines[i]
        if (line ~ /^[[:space:]]*[Pp][Rr][Oo][Xx][Yy][Cc][Oo][Mm][Mm][Aa][Nn][Dd][[:space:]]/ && line ~ /--profile[[:space:]]+/) {
          p = line
          sub(/.*--profile[[:space:]]+/, "", p)
          sub(/[[:space:]].*/, "", p)
          if (p == target) return 1
        }
      }
      return 0
    }
    function flush_block(   i) {
      if (blk_len == 0) return
      if (!block_matches_profile(blk, blk_len)) {
        for (i = 1; i <= blk_len; i++) print blk[i]
      }
      blk_len = 0
      delete blk
    }
    {
      sub(/\r$/, "")
      if ($0 ~ /^[[:space:]]*$/) {
        if (in_host) {
          blk[++blk_len] = $0
          flush_block()
          in_host = 0
        } else {
          for (i = 1; i <= pre_len; i++) print pre[i]
          pre_len = 0; delete pre
          print $0
        }
        next
      }
      if ($0 ~ /^[[:space:]]*#/ && !in_host) {
        pre[++pre_len] = $0
        next
      }
      if ($0 ~ /^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+/) {
        if (in_host) {
          flush_block()
        }
        for (i = 1; i <= pre_len; i++) blk[++blk_len] = pre[i]
        pre_len = 0; delete pre
        blk[++blk_len] = $0
        in_host = 1
        next
      }
      if (in_host) {
        if ($0 ~ /^[[:space:]]*#/) {
          # Comment before next Host block (no blank line separator)
          flush_block()
          in_host = 0
          pre[++pre_len] = $0
        } else {
          blk[++blk_len] = $0
        }
      } else {
        for (i = 1; i <= pre_len; i++) print pre[i]
        pre_len = 0; delete pre
        print $0
      }
    }
    END {
      flush_block()
      for (i = 1; i <= pre_len; i++) print pre[i]
    }
  '
}

ts_extract_ssh_hosts_for_profile() {
  local profile="$1"
  local ssh_config="${2:-$TS_SSH_CONFIG}"
  [[ -f "$ssh_config" ]] || return 0
  local block
  block="$(ts_managed_extract "$ssh_config")" || return 1
  [[ -n "$block" ]] || return 0
  awk -v prof="$profile" '
    function flush_entry() {
      if (host != "" && matched) {
        print host "\t" label
      }
      host = ""; label = ""; matched = 0
    }
    {
      sub(/\r$/, "")
      if ($0 ~ /^[[:space:]]*#/) {
        if (host != "") flush_entry()
        c = $0
        sub(/^[[:space:]]*#[[:space:]]*/, "", c)
        pending = c
        next
      }
      if ($0 ~ /^[[:space:]]*$/) {
        flush_entry()
        pending = ""
        next
      }
      if ($0 ~ /^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+/) {
        flush_entry()
        h = $0
        sub(/^[[:space:]]*[Hh][Oo][Ss][Tt][[:space:]]+/, "", h)
        sub(/[[:space:]]+$/, "", h)
        host = h
        label = pending
        pending = ""
        next
      }
      if (host != "" && $0 ~ /^[[:space:]]*[Pp][Rr][Oo][Xx][Yy][Cc][Oo][Mm][Mm][Aa][Nn][Dd][[:space:]]/ && $0 ~ /--profile[[:space:]]+/) {
        p = $0
        sub(/.*--profile[[:space:]]+/, "", p)
        sub(/[[:space:]].*/, "", p)
        if (p == prof) matched = 1
      }
    }
    END { flush_entry() }
  ' <<<"$block"
}

ts_list_ec2_instances() {
  local profile="$1"
  local region="${2:-}"
  local -a cmd=(aws --profile "$profile" ec2 describe-instances
    --filters "Name=instance-state-name,Values=running,stopped"
    --query 'Reservations[*].Instances[*].[InstanceId, Tags[?Key==`Name`].Value|[0]]'
    --output text)
  [[ -n "$region" ]] && cmd+=(--region "$region")
  "${cmd[@]}"
}

# ---------------------------------------------------------------------------
# Parse ~/.ssh/config for Teamspace EC2/SSM Host entries:
#   - Host starting with "i-", OR
#   - Friendly Host alias with HostName starting with "i-" and SSM ProxyCommand.
# Populates parallel arrays:
#   TS_ALL_HOSTS, TS_ALL_HOSTNAMES, TS_ALL_PROFILES, TS_ALL_USERS, TS_ALL_LABELS
# ---------------------------------------------------------------------------
ts_load_ssh_hosts() {
  local ssh_config="${1:-$TS_SSH_CONFIG}"

  [[ -f "$ssh_config" ]] || ts_die "No SSH config found at $ssh_config"

  TS_ALL_HOSTS=()
  TS_ALL_HOSTNAMES=()
  TS_ALL_PROFILES=()
  TS_ALL_USERS=()
  TS_ALL_LABELS=()

  local current_host=""
  local current_hostname=""
  local current_profile=""
  local current_user="ec2-user"
  local current_label=""
  local current_has_ssm=false
  local pending_comment=""
  local line trimmed host_val proxy_cmd profile_val

  _ts_flush_host() {
    if [[ -n "$current_host" ]] && { [[ "$current_host" =~ ^i- ]] || { [[ "$current_hostname" =~ ^i- ]] && [[ "$current_has_ssm" == true ]]; }; }; then
      TS_ALL_HOSTS+=("$current_host")
      TS_ALL_HOSTNAMES+=("${current_hostname:-$current_host}")
      TS_ALL_PROFILES+=("$current_profile")
      TS_ALL_USERS+=("$current_user")
      TS_ALL_LABELS+=("$current_label")
    fi
  }

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    trimmed="${line#"${line%%[![:space:]]*}"}"

    if [[ -z "$trimmed" ]]; then
      pending_comment=""
      continue
    fi

    if [[ "$trimmed" == \#* ]]; then
      # Ignore section markers like "# BEGIN TEAMSPACE MANAGED"
      if [[ "$trimmed" != "# BEGIN "* && "$trimmed" != "# END "* ]]; then
        pending_comment="${trimmed#\#}"
        pending_comment="${pending_comment#"${pending_comment%%[![:space:]]*}"}"
      else
        pending_comment=""
      fi
      continue
    fi

    if [[ "$trimmed" =~ ^[Hh][Oo][Ss][Tt][[:space:]]+(.+)$ ]]; then
      host_val="${BASH_REMATCH[1]}"
      host_val="${host_val%"${host_val##*[![:space:]]}"}"
      _ts_flush_host
      if [[ "$host_val" == *" "* || "$host_val" == *"*"* || "$host_val" == *"?"* ]]; then
        current_host=""
      else
        current_host="$host_val"
      fi
      current_hostname=""
      current_profile=""
      current_user="ec2-user"
      current_label="$pending_comment"
      current_has_ssm=false
      pending_comment=""
    elif [[ -n "$current_host" ]]; then
      pending_comment=""
      if [[ "$trimmed" =~ ^[Hh][Oo][Ss][Tt][Nn][Aa][Mm][Ee][[:space:]]+(.+)$ ]]; then
        current_hostname="${BASH_REMATCH[1]}"
        current_hostname="${current_hostname%"${current_hostname##*[![:space:]]}"}"
      elif [[ "$trimmed" =~ ^[Pp][Rr][Oo][Xx][Yy][Cc][Oo][Mm][Mm][Aa][Nn][Dd][[:space:]]+(.+)$ ]]; then
        proxy_cmd="${BASH_REMATCH[1]}"
        if [[ "$proxy_cmd" == *"ssm start-session"* || "$proxy_cmd" == *"AWS-StartSSHSession"* ]]; then
          current_has_ssm=true
        fi
        if [[ "$proxy_cmd" =~ --profile[[:space:]]+([^[:space:]]+) ]]; then
          profile_val="${BASH_REMATCH[1]}"
          if [[ "$profile_val" != \$* ]]; then
            current_profile="$profile_val"
          fi
        fi
      elif [[ "$trimmed" =~ ^[Uu][Ss][Ee][Rr][[:space:]]+(.+)$ ]]; then
        current_user="${BASH_REMATCH[1]}"
        current_user="${current_user%"${current_user##*[![:space:]]}"}"
      fi
    else
      pending_comment=""
    fi
  done < "$ssh_config"
  _ts_flush_host
  unset -f _ts_flush_host

  if [[ ${#TS_ALL_HOSTS[@]} -eq 0 ]]; then
    ts_die "No SSH config entries found for hosts starting with 'i-' in $ssh_config"
  fi
}

# ---------------------------------------------------------------------------
# Select AWS profile and SSH host (interactive unless overridden via args).
# Sets: TS_PROFILE, TS_HOST, TS_HOSTNAME, TS_USER, TS_LABEL, TS_INSTANCE_REF
# ---------------------------------------------------------------------------
ts_select_profile_and_host() {
  local profile_override="${1:-}"
  local host_override="${2:-}"

  ts_load_ssh_hosts

  local -a unique_profiles=()
  local profile p already i choice

  for profile in "${TS_ALL_PROFILES[@]}"; do
    already=false
    for p in "${unique_profiles[@]+"${unique_profiles[@]}"}"; do
      [[ "$p" == "$profile" ]] && already=true && break
    done
    $already || unique_profiles+=("$profile")
  done

  local selected_profile=""
  if [[ -n "$profile_override" ]]; then
    local matched=false
    for p in "${unique_profiles[@]}"; do
      if [[ "$p" == "$profile_override" || ( -z "$p" && "$profile_override" == "default" ) ]]; then
        matched=true
        selected_profile="$p"
        break
      fi
    done
    $matched || ts_die "Profile '$profile_override' not found in $TS_SSH_CONFIG"
    echo "✅ Using profile: ${selected_profile:-default}"
  elif [[ -n "$host_override" ]]; then
    # Infer profile from the requested host when --profile was omitted
    local -a matching_profiles=()
    for i in "${!TS_ALL_HOSTS[@]}"; do
      if [[ "${TS_ALL_HOSTS[$i]}" == "$host_override" || "${TS_ALL_HOSTNAMES[$i]}" == "$host_override" ]]; then
        matching_profiles+=("${TS_ALL_PROFILES[$i]}")
      fi
    done
    if [[ ${#matching_profiles[@]} -eq 1 ]]; then
      selected_profile="${matching_profiles[0]}"
      echo "✅ Using profile: ${selected_profile:-default}"
    elif [[ ${#matching_profiles[@]} -eq 0 ]]; then
      ts_die "Host '$host_override' not found in $TS_SSH_CONFIG"
    else
      ts_die "Host '$host_override' matches multiple profiles; specify --profile."
    fi
  elif [[ ${#unique_profiles[@]} -eq 1 ]]; then
    selected_profile="${unique_profiles[0]}"
    echo "✅ Using profile: ${selected_profile:-default}"
  else
    echo ""
    echo "❯ Select AWS profile:"
    for i in "${!unique_profiles[@]}"; do
      echo "  $((i + 1))) ${unique_profiles[$i]:-default}"
    done
    while true; do
      read -rp "Profile [1-${#unique_profiles[@]}]: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#unique_profiles[@]} )); then
        selected_profile="${unique_profiles[$((10#$choice - 1))]}"
        break
      fi
      echo "⚠️  Invalid choice, try again."
    done
  fi

  local -a filtered_hosts=()
  local -a filtered_hostnames=()
  local -a filtered_users=()
  local -a filtered_labels=()

  for i in "${!TS_ALL_HOSTS[@]}"; do
    if [[ "${TS_ALL_PROFILES[$i]}" == "$selected_profile" ]]; then
      filtered_hosts+=("${TS_ALL_HOSTS[$i]}")
      filtered_hostnames+=("${TS_ALL_HOSTNAMES[$i]}")
      filtered_users+=("${TS_ALL_USERS[$i]}")
      filtered_labels+=("${TS_ALL_LABELS[$i]}")
    fi
  done

  if [[ ${#filtered_hosts[@]} -eq 0 ]]; then
    ts_die "No hosts found for profile '${selected_profile:-default}'."
  fi

  local selected_idx=-1
  if [[ -n "$host_override" ]]; then
    for i in "${!filtered_hosts[@]}"; do
      if [[ "${filtered_hosts[$i]}" == "$host_override" || "${filtered_hostnames[$i]}" == "$host_override" ]]; then
        selected_idx="$i"
        break
      fi
    done
    (( selected_idx >= 0 )) || ts_die "Host '$host_override' not found under profile '${selected_profile:-default}'."
  elif [[ ${#filtered_hosts[@]} -eq 1 ]]; then
    selected_idx=0
  else
    echo ""
    echo "❯ Select host:"
    local label
    for i in "${!filtered_hosts[@]}"; do
      label="${filtered_hosts[$i]}"
      if [[ "${filtered_hostnames[$i]}" != "${filtered_hosts[$i]}" ]]; then
        label+=" (${filtered_hostnames[$i]})"
      elif [[ -n "${filtered_labels[$i]}" ]]; then
        label+=" (${filtered_labels[$i]})"
      fi
      echo "  $((i + 1))) $label"
    done
    while true; do
      read -rp "Host [1-${#filtered_hosts[@]}]: " choice
      if [[ "$choice" =~ ^[0-9]+$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#filtered_hosts[@]} )); then
        selected_idx=$((10#$choice - 1))
        break
      fi
      echo "⚠️  Invalid choice, try again."
    done
  fi

  TS_PROFILE="${selected_profile:-default}"
  TS_HOST="${filtered_hosts[$selected_idx]}"
  TS_HOSTNAME="${filtered_hostnames[$selected_idx]}"
  TS_USER="${filtered_users[$selected_idx]}"
  TS_LABEL="${filtered_labels[$selected_idx]}"

  if ts_validate_instance_id "$TS_HOSTNAME"; then
    TS_INSTANCE_REF="$TS_HOSTNAME"
  else
    TS_INSTANCE_REF="$TS_HOST"
  fi

  if [[ -n "$TS_LABEL" && "$TS_LABEL" != "$TS_HOST" ]]; then
    echo "✅ Using host: $TS_HOST ($TS_LABEL)"
  else
    echo "✅ Using host: $TS_HOST"
  fi
}

# ---------------------------------------------------------------------------
# AWS SSO session & region resolution
# ---------------------------------------------------------------------------
ts_ensure_sso_session() {
  local profile="$1"
  local -a aws_cmd=(aws --profile "$profile")
  local sts_output sts_exit sso_start_url sso_session_name

  set +e
  sts_output="$("${aws_cmd[@]}" sts get-caller-identity --output json 2>&1)"
  sts_exit=$?
  set -e

  if [[ $sts_exit -eq 0 ]]; then
    return 0
  fi

  sso_start_url="$("${aws_cmd[@]}" configure get sso_start_url 2>/dev/null || true)"
  sso_session_name="$("${aws_cmd[@]}" configure get sso_session 2>/dev/null || true)"

  if [[ -n "$sso_start_url" || -n "$sso_session_name" ]]; then
    echo "🔐 No active AWS SSO session for profile '$profile'."
    echo "➡  Running: aws sso login --profile $profile"
    aws sso login --profile "$profile"

    set +e
    sts_output="$("${aws_cmd[@]}" sts get-caller-identity --output json 2>&1)"
    sts_exit=$?
    set -e

    if [[ $sts_exit -ne 0 ]]; then
      echo "$sts_output" >&2
      ts_die "AWS SSO login did not produce a usable session for profile '$profile'."
    fi
  else
    echo "$sts_output" >&2
    ts_die "AWS credentials are missing, expired, or invalid for profile '$profile'."
  fi
}

ts_resolve_region() {
  local profile="$1"
  TS_REGION="${2:-${AWS_REGION:-}}"

  if [[ -z "$TS_REGION" ]]; then
    TS_REGION="$(aws --profile "$profile" configure get region 2>/dev/null || true)"
  fi

  if [[ -z "$TS_REGION" ]]; then
    ts_die "No AWS region configured for profile '$profile'. Run: aws configure set region <region> --profile $profile"
  fi
}

# ---------------------------------------------------------------------------
# Wait for SSM agent to report Online after an EC2 instance boots.
# Falls back cleanly if IAM does not permit ssm:DescribeInstanceInformation.
# ---------------------------------------------------------------------------
ts_wait_for_ssm_online() {
  local profile="$1"
  local region="$2"
  local instance_id="$3"
  local max_wait="${4:-90}"
  local elapsed=0
  local interval=3
  local status rc warned_transient=false
  local auth_err_re='ExpiredToken|UnrecognizedClientException|InvalidClientTokenId|AuthFailure|Unable to locate credentials|NoCredentials'

  echo "⏳ Waiting for SSM agent on $instance_id to become Online..."
  while (( elapsed < max_wait )); do
    set +e
    status="$(aws --profile "$profile" ssm describe-instance-information \
      --region "$region" \
      --filters "Key=InstanceIds,Values=${instance_id}" \
      --query 'InstanceInformationList[0].PingStatus' \
      --output text 2>&1)"
    rc=$?
    set -e

    if [[ $rc -ne 0 ]]; then
      if [[ "$status" == *"AccessDenied"* ]]; then
        ts_warn "Cannot check SSM status (AccessDenied); waiting 10s for instance boot..."
        sleep 10
        return 0
      elif [[ "$status" =~ $auth_err_re ]]; then
        echo "$status" >&2
        ts_die "AWS credentials/authentication failed while checking SSM status for $instance_id (profile '$profile')."
      elif [[ "$warned_transient" == false ]]; then
        ts_warn "Transient error checking SSM status for $instance_id; retrying: $status"
        warned_transient=true
      fi
    elif [[ "$status" == "Online" ]]; then
      echo "✅ SSM agent is Online."
      return 0
    fi

    sleep "$interval"
    elapsed=$((elapsed + interval))
  done

  ts_warn "Timed out after ${max_wait}s waiting for SSM Online status; continuing anyway."
}

# ---------------------------------------------------------------------------
# Resolve EC2 instance and start it if stopped/stopping/pending.
# Sets: TS_INSTANCE_ID, TS_INSTANCE_STATE, TS_VPC_ID
# ---------------------------------------------------------------------------
ts_ensure_instance_running() {
  local profile="$1"
  local region="$2"
  local instance_ref="$3"
  local -a aws_cmd=(aws --profile "$profile")
  local -a describe_args=()
  local describe_output describe_exit started=false

  echo "🔍 Resolving instance: $instance_ref (region: $region)"

  if ts_validate_instance_id "$instance_ref"; then
    describe_args=(--instance-ids "$instance_ref")
  else
    describe_args=(--filters "Name=tag:Name,Values=$instance_ref" "Name=instance-state-name,Values=pending,running,stopping,stopped")
  fi

  set +e
  describe_output="$("${aws_cmd[@]}" ec2 describe-instances \
    --region "$region" \
    "${describe_args[@]}" \
    --query "Reservations[].Instances[] | [0].[InstanceId,State.Name,VpcId]" \
    --output text 2>&1)"
  describe_exit=$?
  set -e

  if [[ $describe_exit -ne 0 ]]; then
    echo "$describe_output" >&2
    if [[ "$describe_output" == *"NoCredentials"* || "$describe_output" == *"Unable to locate credentials"* || "$describe_output" == *"ExpiredToken"* ]]; then
      ts_die "AWS credentials are missing/expired for profile '$profile'. Run: aws sso login --profile $profile"
    fi
    exit "$describe_exit"
  fi

  read -r TS_INSTANCE_ID TS_INSTANCE_STATE TS_VPC_ID <<<"$describe_output"
  [[ "${TS_VPC_ID:-}" == "None" ]] && TS_VPC_ID=""

  if [[ -z "${TS_INSTANCE_ID:-}" || "$TS_INSTANCE_ID" == "None" ]]; then
    ts_die "No EC2 instance found for '$instance_ref' in pending/running/stopping/stopped state."
  fi

  echo "✅ Found instance ID: $TS_INSTANCE_ID (state: $TS_INSTANCE_STATE${TS_VPC_ID:+, vpc: $TS_VPC_ID})"

  case "$TS_INSTANCE_STATE" in
    stopped)
      echo "⏳ Instance is stopped. Starting instance: $TS_INSTANCE_ID"
      "${aws_cmd[@]}" ec2 start-instances --region "$region" --instance-ids "$TS_INSTANCE_ID" >/dev/null
      echo "⏳ Waiting for instance to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
    stopping)
      echo "⏳ Instance is stopping. Waiting for it to stop first..."
      "${aws_cmd[@]}" ec2 wait instance-stopped --region "$region" --instance-ids "$TS_INSTANCE_ID"
      echo "⏳ Starting instance: $TS_INSTANCE_ID"
      "${aws_cmd[@]}" ec2 start-instances --region "$region" --instance-ids "$TS_INSTANCE_ID" >/dev/null
      echo "⏳ Waiting for instance to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
    pending)
      echo "⏳ Instance is pending. Waiting for it to become running..."
      "${aws_cmd[@]}" ec2 wait instance-running --region "$region" --instance-ids "$TS_INSTANCE_ID"
      started=true
      ;;
  esac

  if $started; then
    ts_wait_for_ssm_online "$profile" "$region" "$TS_INSTANCE_ID"
  fi
}

# ---------------------------------------------------------------------------
# Pure-bash IPv4 arithmetic: add an integer offset to an IPv4 address.
# Example: ts_ipv4_add 10.120.0.0 2 -> 10.120.0.2
# ---------------------------------------------------------------------------
ts_ipv4_add() {
  local ip="$1"
  local offset="${2:-0}"
  local o1 o2 o3 o4 num

  if [[ ! "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    return 1
  fi

  o1=$((10#${BASH_REMATCH[1]}))
  o2=$((10#${BASH_REMATCH[2]}))
  o3=$((10#${BASH_REMATCH[3]}))
  o4=$((10#${BASH_REMATCH[4]}))

  if (( o1 > 255 || o2 > 255 || o3 > 255 || o4 > 255 )); then
    return 1
  fi

  num=$(( ((o1 << 24) | (o2 << 16) | (o3 << 8) | o4) + offset ))
  if (( num < 0 || num > 4294967295 )); then
    return 1
  fi

  printf '%d.%d.%d.%d\n' \
    $(( (num >> 24) & 255 )) \
    $(( (num >> 16) & 255 )) \
    $(( (num >> 8) & 255 )) \
    $(( num & 255 ))
}

# ---------------------------------------------------------------------------
# Discover VPC IPv4 CIDRs and primary AWS VPC DNS IP (VPC base + 2).
# Sets: TS_VPC_CIDRS (array), TS_VPC_DNS_IP
# Fails soft (leaves empty) if IAM does not permit ec2:DescribeVpcs.
# ---------------------------------------------------------------------------
ts_discover_vpc_network() {
  local profile="$1"
  local region="$2"
  local vpc_id="$3"

  TS_VPC_CIDRS=()
  TS_VPC_DNS_IP=""

  [[ -n "$vpc_id" ]] || return 0

  local raw_cidrs rc cidr primary_ip
  set +e
  raw_cidrs="$(aws --profile "$profile" ec2 describe-vpcs \
    --region "$region" \
    --vpc-ids "$vpc_id" \
    --query "Vpcs[0].CidrBlockAssociationSet[?CidrBlockState.State=='associated'].CidrBlock" \
    --output text 2>/dev/null)"
  rc=$?
  set -e

  if [[ $rc -ne 0 || -z "$raw_cidrs" || "$raw_cidrs" == "None" ]]; then
    return 0
  fi

  for cidr in $raw_cidrs; do
    if [[ "$cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
      TS_VPC_CIDRS+=("$cidr")
    fi
  done

  if [[ ${#TS_VPC_CIDRS[@]} -gt 0 ]]; then
    primary_ip="${TS_VPC_CIDRS[0]%%/*}"
    TS_VPC_DNS_IP="$(ts_ipv4_add "$primary_ip" 2 || true)"
  fi
}
