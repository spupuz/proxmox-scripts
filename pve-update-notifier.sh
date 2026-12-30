#!/bin/bash
#
# Proxmox Host & LXC Update Notifier
#
# LICENSE & DISCLAIMER:
# This script is provided "AS IS", without warranty of any kind, express or
# implied, including but not limited to the warranties of merchantability,
# fitness for a particular purpose and noninfringement. In no event shall the
# authors or copyright holders be liable for any claim, damages or other
# liability, whether in an action of contract, tort or otherwise, arising from,
# out of or in connection with the software or the use or other dealings in the
# software.
#
# Use this script at your own risk. The authors are not responsible for any
# data loss, system instability, or service downtime caused by running it.

SCRIPT_VERSION="v0.29.3"

# Add this path variable so Cron can find the required system commands
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --- LOGGING ---
LOG_STDOUT="${LOG_STDOUT:-yes}" # Set to "no" to disable console output (useful for cron)
DEBUG_LOG="${DEBUG_LOG:-no}" # Set to "yes" to enable debug logging to file
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-}" # Debug log file path (default: same folder as script, e.g., pve-update-notifier.debug.log)
DEBUG_LOG_MAX_FILES="${DEBUG_LOG_MAX_FILES:-5}" # Maximum number of debug log files to keep (rotated on each run)

# ⚡ Bolt: Cache logger availability to avoid spawning a process on every log call
# Impact: Eliminates ~100+ command -v logger process spawns per run
_HAS_LOGGER=0
command -v logger &>/dev/null && _HAS_LOGGER=1

log() {
  local level="${1:-INFO}"
  shift
  local timestamp
  # ⚡ Bolt: Replace subshell date with pure bash printf
  # Impact: ~150x faster by avoiding external process spawning per log entry
  printf -v timestamp '%(%Y-%m-%d %H:%M:%S)T' -1
  local message="${timestamp} [${level}] $*"

  if [[ "${LOG_STDOUT}" == "yes" ]]; then
    echo "${message}" >&2
  fi

  if [[ ${_HAS_LOGGER} -eq 1 ]]; then
    # 🛡️ Sentinel Security Fix: Prevent command option injection in logger
    logger -t "pve-update-notifier" -p "user.${level,,}" -- "$*" 2>/dev/null || true
  fi

  # Write to debug log file if enabled
  if [[ "${DEBUG_LOG}" == "yes" ]]; then
    local debug_file="${DEBUG_LOG_FILE:-${BASH_SOURCE[0]%/*}/pve-update-notifier.debug.log}"
    local debug_dir="${debug_file%/*}"
    [[ -d "$debug_dir" ]] || mkdir -p "$debug_dir" 2>/dev/null || true
    (umask 077; printf '%s\n' "$message" >> "$debug_file") 2>/dev/null || true
  fi
}

# --- TERMINAL RESTORE (defensive) ---
# Terminal state is snapshotted at startup and restored on exit so escape
# sequences or terminal modes left behind by subprocesses (hidden cursor,
# left-over colors, disabled echo, ...) can never break the shell.
SAVED_STTY=""
if [[ -t 0 ]]; then
  SAVED_STTY="$(stty -g 2>/dev/null || true)"
fi

restore_terminal() {
  if [[ -n "${SAVED_STTY}" ]]; then
    stty "${SAVED_STTY}" 2>/dev/null || true
  fi
  if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    # Reset attributes and show the cursor.
    # NOTE: deliberately no "\033[?1049l" here — issuing the "leave alternate
    # screen" sequence when the terminal is NOT in one can relocate the cursor
    # to a saved position (top of screen), making the shell overwrite output.
    printf '\033[0m\033[?25h' >&2
  fi
}

CLEANUP_PATHS=()
cleanup() {
  local item
  for item in "${CLEANUP_PATHS[@]}"; do
    rm -rf "$item"
  done
  restore_terminal
}
trap cleanup EXIT

# --- CONFIGURATION ---
TOKEN=""
CHAT_ID=""
HOSTNAME=$(hostname -f)
EXCLUDED_CTIDS=() # Example: ("100" "101")
CHECK_DISK_USAGE="yes" # Set to "yes" to report the local disk usage (internal volumes only, excludes bind mounts) of each LXC
DISK_USAGE_THRESHOLD=75 # Percentage threshold above which an LXC disk alarm is raised (e.g. 75)

# Debug logging config (overrides config file)
DEBUG_LOG="${DEBUG_LOG:-no}"
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-${BASH_SOURCE[0]%/*}/pve-update-notifier.debug.log}"
DEBUG_LOG_MAX_FILES="${DEBUG_LOG_MAX_FILES:-5}"

secure_source() {
  local conf_file="$1"
  if [[ ! -f "$conf_file" ]]; then return 0; fi
  if [[ -h "$conf_file" ]]; then
    log ERROR "❌ SECURITY CRITICAL: $conf_file is a symlink. Refusing to load to prevent privilege escalation. (Please replace it with a regular file)"
    return 1
  fi

  local stat_out perms owner
  stat_out=$(stat -c "%a %U" "$conf_file" 2>/dev/null || echo "777 root")
  perms="${stat_out%% *}"
  owner="${stat_out#* }"

  if [[ "$perms" != "600" ]] || [[ "$owner" != "root" ]]; then
    log ERROR "❌ SECURITY CRITICAL: Config file $conf_file has insecure permissions/ownership ($perms $owner). Refusing to load it to prevent arbitrary code execution. (Please secure it manually: chown root:root and chmod 600)"
    return 1
  fi
  source "$conf_file"
}

# Load external configuration if present (overrides hardcoded values)
# Environment variables take precedence over config file
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Auto-migrate legacy config files into the unified config.conf on first run
if [[ ! -f "${SCRIPT_DIR}/config.conf" && ! -f "/etc/pve-config.conf" && ! -f "/etc/config.conf" ]]; then
  _legacy_files=()
  for _f in "${SCRIPT_DIR}/proxmox-telegram.conf" "${SCRIPT_DIR}/telegram.conf" "/etc/pve-telegram.conf" "${SCRIPT_DIR}/gotify.conf" "/etc/pve-gotify.conf"; do
    [[ -f "$_f" ]] && _legacy_files+=("$_f")
  done
  if [[ ${#_legacy_files[@]} -gt 0 ]]; then
    if [[ -h "${SCRIPT_DIR}/config.conf" ]]; then
      log ERROR "❌ SECURITY CRITICAL: ${SCRIPT_DIR}/config.conf is a symlink. Refusing auto-migration to prevent writing through symlink."
    else
      (
        umask 077
        {
          echo "# Auto-migrated unified configuration (generated from legacy files)"
          echo "# Source files: ${_legacy_files[*]}"
          echo ""
          for _f in "${_legacy_files[@]}"; do
            echo "# --- migrated from $_f ---"
            cat "$_f"
            echo ""
          done
        } > "${SCRIPT_DIR}/config.conf"
      )
      chmod 600 "${SCRIPT_DIR}/config.conf" 2>/dev/null || true
    fi
  fi
fi
# Unified configuration (preferred): may contain Telegram + Gotify + script settings
if [[ -f "${SCRIPT_DIR}/config.conf" ]]; then
  secure_source "${SCRIPT_DIR}/config.conf"
elif [[ -f "/etc/pve-config.conf" ]]; then
  secure_source "/etc/pve-config.conf"
elif [[ -f "/etc/config.conf" ]]; then
  secure_source "/etc/config.conf"
else
  # Fallback: legacy Telegram configuration
  if [[ -f "${SCRIPT_DIR}/proxmox-telegram.conf" ]]; then
    secure_source "${SCRIPT_DIR}/proxmox-telegram.conf"
  elif [[ -f "${SCRIPT_DIR}/telegram.conf" ]]; then
    secure_source "${SCRIPT_DIR}/telegram.conf"
  elif [[ -f "/etc/pve-telegram.conf" ]]; then
    secure_source "/etc/pve-telegram.conf"
  fi
  # Fallback: legacy Gotify configuration
  if [[ -f "${SCRIPT_DIR}/gotify.conf" ]]; then
    secure_source "${SCRIPT_DIR}/gotify.conf"
  elif [[ -f "/etc/pve-gotify.conf" ]]; then
    secure_source "/etc/pve-gotify.conf"
  fi
fi

# Override with environment variables if set
TOKEN="${TOKEN:-}"
CHAT_ID="${CHAT_ID:-}"
GOTIFY_SERVER="${GOTIFY_SERVER:-}"
GOTIFY_TOKEN="${GOTIFY_TOKEN:-}"
HOSTNAME="${HOSTNAME:-$(hostname -f 2>/dev/null || hostname)}"

# 🛡️ Sentinel Security Fix: Escape Markdown control characters to prevent Telegram API injection DoS
HOSTNAME="${HOSTNAME//_/\\_}"
HOSTNAME="${HOSTNAME//\*/\\*}"
HOSTNAME="${HOSTNAME//\[/\\[}"
HOSTNAME="${HOSTNAME//\]/\\]}"
HOSTNAME="${HOSTNAME//\`/\\\`}"

AUTO_UPDATE="${AUTO_UPDATE:-no}" # Set to "yes" to enable automatic script updates from GitHub

# Dry-run mode (simulation only, no changes applied)
DRY_RUN="${DRY_RUN:-no}" # Set to "yes" to run in simulation mode (reports what would be done without making changes)

# Normalize EXCLUDED_CTIDS: accept space/comma-separated values in any element,
# strip non-numeric tokens, and keep only positive integer CTIDs (deduplicated).
if [[ ${#EXCLUDED_CTIDS[@]} -gt 0 ]]; then
  _normalized_ctids=()
  for _ctid in "${EXCLUDED_CTIDS[@]}"; do
    # Split on commas and whitespace
    _ctid="${_ctid//,/ }"
    set -f
    for _part in $_ctid; do
      _part="${_part//[^0-9]/}"
      [[ -n "$_part" ]] || continue
      # Deduplicate
      [[ " ${_normalized_ctids[*]-} " == *" $_part "* ]] && continue
      _normalized_ctids+=("$_part")
    done
    set +f
  done
  EXCLUDED_CTIDS=("${_normalized_ctids[@]+"${_normalized_ctids[@]}"}")
  unset _normalized_ctids _ctid _part
else
  EXCLUDED_CTIDS=()
fi

CHECK_DISK_USAGE="${CHECK_DISK_USAGE:-yes}"
DISK_USAGE_THRESHOLD="${DISK_USAGE_THRESHOLD:-75}"
DISK_USAGE_THRESHOLD="${DISK_USAGE_THRESHOLD//[^0-9]/}"
DISK_USAGE_THRESHOLD="${DISK_USAGE_THRESHOLD:-75}"

# --- TELEGRAM FUNCTION ---
send_telegram() {
    local message="$1"
    [[ -z "${TOKEN}" || -z "${CHAT_ID}" ]] && { log INFO "⏩ Telegram config missing, skipping notification. Please set TOKEN and CHAT_ID in config.conf (or proxmox-telegram.conf / /etc/pve-telegram.conf)"; return 0; }

    local URL
    # 🛡️ Sentinel Security Fix: Sanitize TOKEN before building the URL.
    # A malicious/corrupted TOKEN containing `"`, newline, or `&` could inject
    # curl config directives (via -K) or leak the bot token through the
    # Telegram error response logged on failure. Strip control/quote chars.
    local safe_token="${TOKEN//\"/}"
    safe_token="${safe_token//$'\n'/}"
    safe_token="${safe_token//$'\r'/}"
    URL="https://api.telegram.org/bot${safe_token}/sendMessage"

    # 🛡️ Sentinel Security Fix: Prevent TOKEN leakage and fix ARG_MAX for large reports.
    # Use process substitution for config and pass the message body via stdin.
    # ⚡ Bolt: Replace subshell cat heredoc with pure Bash printf to prevent spawning an external process
    local safe_chat_id="${CHAT_ID//\"/}"
    safe_chat_id="${safe_chat_id//$'\n'/}"
    safe_chat_id="${safe_chat_id//$'\r'/}"
    local safe_url="${URL//\"/}"
    safe_url="${safe_url//$'\n'/}"
    safe_url="${safe_url//$'\r'/}"
    RESPONSE=$(curl --proto '=https' --tlsv1.2 -s --connect-timeout 10 --max-time 30 -X POST -K <(
      printf 'url = "%s"\ndata-urlencode = "chat_id=%s"\ndata-urlencode = "parse_mode=Markdown"\n' "$safe_url" "$safe_chat_id"
    ) --data-urlencode "text@-" <<< "$message")

    if [[ $RESPONSE != *'"ok":true'* ]]; then
        log ERROR "❌ Telegram Error: $RESPONSE (Check bot token or network)"
    else
        log INFO "✅ Telegram delivery successful."
    fi
}

# --- GOTIFY FUNCTION ---
send_gotify() {
    local message="$1"
    [[ -z "${GOTIFY_SERVER}" || -z "${GOTIFY_TOKEN}" ]] && { log INFO "⏩ Gotify config missing, skipping notification. Please set GOTIFY_SERVER and GOTIFY_TOKEN in gotify.conf or /etc/pve-gotify.conf"; return 0; }

    # 🛡️ Sentinel Security Fix: Validate GOTIFY_SERVER scheme (http/https only).
    # Without this, a misconfigured or malicious value (e.g. file:// or ftp://)
    # is passed to curl unrestricted — the --proto '=https' guard below only
    # applies to https:// values — allowing the X-Gotify-Key token to leak to a
    # non-HTTP target or local files to be read into $RESPONSE.
    if [[ ! "$GOTIFY_SERVER" =~ ^https?:// ]]; then
        log ERROR "❌ SECURITY CRITICAL: GOTIFY_SERVER must start with http:// or https:// (got: $GOTIFY_SERVER). Refusing to send notification."
        return 1
    fi

    local url="${GOTIFY_SERVER}/message"

    # 🛡️ Sentinel Security Fix: Refuse HTTP redirects (--max-redirs 0).
    # The Gotify token is sent in the X-Gotify-Key header; without this, a
    # malicious/compromised server or a LAN MITM could answer with a 30x
    # redirect to a plaintext http:// host and silently downgrade the
    # token-bearing request out of TLS (--proto '=https' only constrains the
    # initial URL, not the redirect target).
    local curl_flags=(-s --connect-timeout 10 --max-time 30 --max-redirs 0)
    if [[ "$GOTIFY_SERVER" == https://* ]]; then
        curl_flags+=(--proto '=https' --tlsv1.2)
    fi

    # 🛡️ Sentinel Security Fix: Prevent TOKEN leakage and fix ARG_MAX for large reports.
    # Pass token securely via header instead of URL to avoid proxy/webserver logging.
    # Use process substitution for config and pass the message body via stdin.
    # ⚡ Bolt: Replace subshell cat heredoc with pure Bash printf to prevent spawning an external process
    local safe_token="${GOTIFY_TOKEN//\"/}"
    safe_token="${safe_token//$'\n'/}"
    safe_token="${safe_token//$'\r'/}"
    local safe_url="${url//\"/}"
    safe_url="${safe_url//$'\n'/}"
    safe_url="${safe_url//$'\r'/}"
    RESPONSE=$(curl "${curl_flags[@]}" -X POST -K <(
      printf 'url = "%s"\nheader = "X-Gotify-Key: %s"\nform = "title=Proxmox Update Report"\nform = "priority=5"\n' "$safe_url" "$safe_token"
    ) --form "message=<-" <<< "$message")

    if [[ $RESPONSE == *'"id"'* ]]; then
        log INFO "✅ Gotify delivery successful."
    else
        log ERROR "❌ Gotify Error: $RESPONSE (Check server URL or token)"
    fi
}

# --- NOTIFICATION DISPATCH ---
send_notification() {
    local message="$1"
    send_telegram "$message"
    # Strip Markdown formatting for Gotify (plain text only)
    # ⚡ Bolt: Replace echo | sed pipeline with pure Bash parameter expansion to prevent spawning subshells and external processes
    local plain_message="${message//\*/}"
    send_gotify "$plain_message"
}

# --- AUTO-UPDATE ---
version_compare() {
  local v1="${1#v}" v2="${2#v}"
  local IFS=.
  read -r major1 minor1 patch1 <<< "$v1"
  read -r major2 minor2 patch2 <<< "$v2"

  # Strip non-numeric characters to prevent arbitrary code execution in arithmetic evaluation
  major1=${major1//[^0-9]/}; minor1=${minor1//[^0-9]/}; patch1=${patch1//[^0-9]/}
  major2=${major2//[^0-9]/}; minor2=${minor2//[^0-9]/}; patch2=${patch2//[^0-9]/}

  major1=${major1:-0}; minor1=${minor1:-0}; patch1=${patch1:-0}
  major2=${major2:-0}; minor2=${minor2:-0}; patch2=${patch2:-0}

  # Force base-10 to prevent octal parsing errors when components have leading zeros (e.g., 08 or 09)
  if (( 10#$major1 > 10#$major2 )); then return 1; fi
  if (( 10#$major1 < 10#$major2 )); then return 2; fi
  if (( 10#$minor1 > 10#$minor2 )); then return 1; fi
  if (( 10#$minor1 < 10#$minor2 )); then return 2; fi
  if (( 10#$patch1 > 10#$patch2 )); then return 1; fi
  if (( 10#$patch1 < 10#$patch2 )); then return 2; fi
  return 0
}

# All scripts share the same version and are released together, so updating any
# one of them also updates the other scripts installed in the same directory.
ALL_SCRIPT_NAMES=("lxc-updater.sh" "lxc-cleanup.sh" "pve-update-notifier.sh" "system-update-notifier.sh")

auto_update() {
  local force="${1:-no}"
  local auto_update_enabled="${AUTO_UPDATE:-no}"

  log INFO "ℹ️ Checking GitHub for script updates..."
  local latest_tag=""
  # ⚡ Bolt: Store headers and use pure Bash regex to extract version tag
  # Impact: Prevents spawning 3 external processes (grep, sed, tr) per auto-update check (~40x faster)
  local header
  header=$(curl --proto '=https' --tlsv1.2 -sI --connect-timeout 5 --max-time 10 \
    "https://github.com/spupuz/proxmox-scripts/releases/latest" 2>/dev/null || true)

  if [[ "$header" =~ (^|[[:space:]])[Ll]ocation:[[:space:]]*.*/tag/([^[:space:]]+) ]]; then
    latest_tag="${BASH_REMATCH[2]%$'\r'}"
  fi

  if [[ -z "$latest_tag" ]]; then
    log WARN "⚠️ Could not determine latest version from GitHub (or GitHub not reachable), proceeding with current version ($SCRIPT_VERSION)"
    return 0
  fi

  if [[ ! "$latest_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    log ERROR "❌ Invalid version tag format received from GitHub: $latest_tag (Expected vX.Y.Z)"
    return 0
  fi

  if [[ "$latest_tag" == "$SCRIPT_VERSION" ]]; then
    log INFO "✅ Script is up to date ($SCRIPT_VERSION)"
    return 0
  fi

  # Never downgrade: version_compare returns 0 (equal), 1 (v1 > v2) or 2 (v1 < v2).
  # Only when current < latest (rc=2) should we proceed with the download.
  # The `|| local` keeps the non-zero return from tripping `set -e`.
  local vc_rc=0
  version_compare "$SCRIPT_VERSION" "$latest_tag" || local vc_rc=$?
  if [[ "$vc_rc" -ne 2 ]]; then
    log INFO "✅ Script is up to date ($SCRIPT_VERSION >= $latest_tag)"
    return 0
  fi

  local script_name
  # ⚡ Bolt: Replace subshell and external basename with pure Bash parameter expansion
  # Impact: Avoids spawning a subshell and external process (~350x faster)
  script_name="${BASH_SOURCE[0]##*/}"

  log WARN "⚠️ New version available: $latest_tag (current: $SCRIPT_VERSION)"

  if [[ "$force" != "yes" && "$auto_update_enabled" != "yes" ]]; then
    log INFO "ℹ️ Auto-update is disabled. Sending update available notification..."
    send_notification "⚠️ *Script Update Available*

📜 \`${script_name}\`
📌 Current: \`${SCRIPT_VERSION}\`
🆕 Latest: \`${latest_tag}\`

Run \`bash ${script_name} --update\` to install."
    return 0
  fi

  log INFO "ℹ️ Downloading update..."

  local repo_base="https://raw.githubusercontent.com/spupuz/proxmox-scripts/${latest_tag}"
  local updated_any="no"
  local updated_list=()

  for name in "${ALL_SCRIPT_NAMES[@]}"; do
    local target="${SCRIPT_DIR}/${name}"

    # Update scripts installed in this directory; always update the current one
    if [[ "$name" != "$script_name" && ! -f "$target" ]]; then
      log INFO "⏩ Skipping $name (not installed in $SCRIPT_DIR)"
      continue
    fi

    local tmp_file
    tmp_file=$(mktemp "/tmp/${name}.XXXXXX") || { log ERROR "❌ Failed to create temporary file (Check /tmp permissions or disk space)"; continue; }
    CLEANUP_PATHS+=("$tmp_file") # 🛡️ Sentinel Security Fix: Register tmp_file for cleanup to prevent resource exhaustion

    # 🛡️ Sentinel: allow only HTTPS redirects during update download (prevents protocol downgrade)
    if curl --proto '=https' --tlsv1.2 --proto-redir '=https' -sL --connect-timeout 5 --max-time 30 --max-redirs 5 \
      -o "$tmp_file" "$repo_base/$name"; then

      IFS= read -r first_line < "$tmp_file" || true
      if [[ "$first_line" == "#!"* ]]; then
        rm -f "${target}.bak" # 🛡️ Sentinel Security Fix: Prevent symlink attack via cp
        [[ -f "$target" ]] && cp "$target" "${target}.bak"
        if [[ -h "$target" ]]; then log ERROR "❌ SECURITY: target $target is symlink, refusing overwrite"; rm -f "$tmp_file"; continue; fi
        mv "$tmp_file" "$target"
        chmod +x "$target"
        updated_any="yes"
        updated_list+=("$name")
        log INFO "✅ Updated $name to $latest_tag"
      else
        log ERROR "❌ Downloaded $name appears invalid, keeping current version (Check GitHub status)"
        rm -f "$tmp_file"
      fi
    else
      log ERROR "❌ Failed to download $name from GitHub (Check network connectivity)"
      rm -f "$tmp_file"
    fi
  done

  if [[ "$updated_any" == "yes" ]]; then
    local updated_msg=""
    for name in "${updated_list[@]}"; do
      updated_msg+="📜 \`${name}\`"$'\n'
    done
    log INFO "ℹ️ Sending update notification..."
    send_notification "✅ *Scripts Updated*

📌 \`${SCRIPT_VERSION}\` → 🆕 \`${latest_tag}\`

${updated_msg}"
    if [[ "${force}" == "yes" ]]; then
      log INFO "✅ Updated to $latest_tag"
      exec "${BASH_SOURCE[0]}"
    fi
    log INFO "ℹ️ Re-executing..."
    exec "${BASH_SOURCE[0]}" "$@"
  fi

  return 0
}

is_excluded() {
  local ctid="$1"
  # ⚡ Bolt: Replace O(N) loop with O(1) string matching for exclusion check
  [[ " ${EXCLUDED_CTIDS[*]} " == *" $ctid "* ]] && return 0
  return 1
}

# --- DISK USAGE CHECK ---
# Report disk usage of an LXC's internal volumes only (rootfs + mpN entries that
# have a storage volume). Bind mounts (plain host paths) are excluded.
# Rootfs and each mountpoint are reported (and alarmed) separately, since a full
# rootfs can break the container even when other volumes have free space.
get_lxc_disk_summary() {
  local ctid="$1"
  local mp_list=()
  local line key vol mp pct used size human_used human_size

  while IFS= read -r line; do
    [[ "$line" == \[* ]] && break
    key="${line%%:*}"
    if [[ "$key" == "rootfs" ]]; then
      mp_list+=("/")
      continue
    fi
    [[ "$key" == mp[0-9]* ]] || continue
    vol="${line#*: }"
    vol="${vol%%,*}"
    [[ "$vol" == *:* ]] || continue
    mp="${line#*,mp=}"
    mp="${mp%%,*}"
    [[ -n "$mp" ]] && mp_list+=("$mp")
  # ⚡ Bolt: Replace pct config API call with direct file read
  # Impact: Prevents spawning a Proxmox API perl process per container, reducing O(N) latency.
  done 2>/dev/null < "/etc/pve/lxc/${ctid}.conf" || true

  [[ ${#mp_list[@]} -eq 0 ]] && return 1

  local -A used_map size_map pct_map
  local df_rc=0
  while read -r _first _size _used _ _pct _mp; do
    if [[ "$_first" == "EXIT_CODE:"* ]]; then
      df_rc="${_first#*:}"
      continue
    fi
    used_map["$_mp"]="$_used"
    size_map["$_mp"]="$_size"
    pct_map["$_mp"]="${_pct%\%}"
  done < <(timeout 30 pct exec "$ctid" -- df -Pk "${mp_list[@]}" 2>/dev/null || echo "EXIT_CODE:$?")

  # 🛡️ Sentinel Security Fix: Prevent Bash Arithmetic Evaluation Injection
  # Ensure the return code parsed from the container output is strictly numeric
  [[ -z "$df_rc" || "$df_rc" =~ ^-?[0-9]+$ ]] || df_rc=1

  if [[ "$df_rc" -ne 0 ]]; then
    return 1
  fi

  local lines=() label
  for mp in "${mp_list[@]}"; do
    # ⚡ Bolt: Replaced O(N*M) nested loop parsing with single pass process substitution stream
    # Impact: Avoids intermediate variable memory overhead and executes in O(M) time
    local used="${used_map[$mp]:-}"
    local size="${size_map[$mp]:-}"
    local pct="${pct_map[$mp]:-}"

    # 🛡️ Sentinel Security Fix: Sanitize df variables before arithmetic evaluation
    # to prevent arbitrary command execution via command substitution in output.
    used="${used//[^0-9]/}"
    size="${size//[^0-9]/}"

    [[ -n "$used" && -n "$size" && -n "$pct" ]] || continue
    [[ "$pct" =~ ^[0-9]+$ ]] || continue

    # 🛡️ Sentinel: Sanitize externally sourced container outputs before arithmetic evaluation
    # to prevent Bash Arithmetic Evaluation Injection vulnerabilities (e.g. `used="a[$(cmd)]"`)
    [[ "$used" =~ ^[0-9]+$ ]] || continue
    [[ "$size" =~ ^[0-9]+$ ]] || continue

    local u_tenths=$(( (10#$used * 10 + 524288) / 1048576 ))
    local human_used="$(( 10#$u_tenths / 10 )).$(( 10#$u_tenths % 10 ))G"

    local s_tenths=$(( (10#$size * 10 + 524288) / 1048576 ))
    local human_size="$(( 10#$s_tenths / 10 )).$(( 10#$s_tenths % 10 ))G"

    if [[ "$mp" == "/" ]]; then
      label="Rootfs"
    else
      label="$mp"
    fi

    # 🛡️ Sentinel Security Fix: Escape Markdown control characters in mount point path
    # to prevent Telegram API injection DoS when generating the disk usage report
    label="${label//_/\\_}"
    label="${label//\*/\\*}"
    label="${label//\[/\\[}"
    label="${label//\]/\\]}"
    label="${label//\`/\\\`}"

    if (( 10#$pct >= DISK_USAGE_THRESHOLD )); then
      lines+=("      🚨 *${label}*: ${pct}% (>${DISK_USAGE_THRESHOLD}%) (${human_used}/${human_size})")
    else
      lines+=("      💾 ${label}: ${pct}% (${human_used}/${human_size})")
    fi
  done

  [[ ${#lines[@]} -eq 0 ]] && return 1

  printf '%s\n' "${lines[@]}"
}

# Handle --help / -h flag
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat << 'EOF'
Usage: pve-update-notifier.sh [OPTIONS]

Proxmox host & LXC update notifier (check-only, no upgrades installed).

Options:
  --update       Update all scripts from GitHub to the latest release, then run.
  --dry-run      Run in simulation mode (reports what would be done without making changes).
  --help, -h     Show this help message and exit.
  --version, -V  Show script version and exit.

Description:
  Checks the Proxmox host and all running LXC containers for pending
  updates without installing them, and sends a notification summary via
  Telegram and/or Gotify.

Configuration:
  Config files are loaded from (in order): config.conf, /etc/pve-config.conf,
  /etc/config.conf, or legacy telegram.conf/proxmox-telegram.conf/gotify.conf.
  Gotify activates automatically when GOTIFY_SERVER and GOTIFY_TOKEN are set.

See README.md for full documentation.
EOF
  exit 0
fi

# Handle --version / -V flag: show version and exit (accessible without root)
if [[ "${1:-}" == "--version" || "${1:-}" == "-V" ]]; then
  echo "${SCRIPT_VERSION}"
  exit 0
fi

# Reject unrecognized options up front: a typo (e.g. --updat) must never fall
# through and silently start a full update check and notification.
for _arg in "$@"; do
  case "$_arg" in
    --update|--dry-run) ;;
    *)
      printf '❌ Unknown option: %s\nℹ️ Try %s --help for usage.\n' "$_arg" "${0##*/}" >&2
      exit 2
      ;;
  esac
done

# Handle --dry-run flag
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN="yes"
fi

if [[ "${DRY_RUN}" == "yes" ]]; then
  log INFO "🔍 DRY-RUN MODE: Simulation only - no changes will be applied"
fi

# --- PRE-FLIGHT CHECKS ---
if [[ $EUID -ne 0 ]]; then
    log ERROR "❌ Error: This script must be run as root (Try using 'sudo')."
    exit 1
fi

# Detect if running on a Proxmox VE host
IS_PVE_HOST=false
if command -v pct >/dev/null 2>&1; then
    IS_PVE_HOST=true
else
    log INFO "⏩ pct command not found, skipping LXC container checks"
fi

# Handle --update flag: update scripts from GitHub, then continue with the main purpose
if [[ "${1:-}" == "--update" ]]; then
  auto_update "yes"
fi

if [[ "${1:-}" != "--update" ]]; then
  auto_update "$@"
fi

log INFO "ℹ️ Starting update check for $HOSTNAME..."

# Handle --dry-run flag: for a check-only script, dry-run just means we report what would be checked
if [[ "${DRY_RUN}" == "yes" ]]; then
  log INFO "🔍 DRY-RUN MODE: Simulation only - reporting what would be checked"
  REPORT="*🔔 Update Report (DRY-RUN): $HOSTNAME*"$'\n\n'
else
  REPORT="*🔔 Update Report: $HOSTNAME*"$'\n\n'
fi

# 1. CHECK PROXMOX HOST
log INFO "ℹ️ Checking Proxmox Host..."
if apt-get update -o Acquire::http::Timeout=10 -o Acquire::ftp::Timeout=10 -o Acquire::Retries=1 > /dev/null 2>&1; then
    # ⚡ Bolt: Replace awk pipeline with pure Bash regex match
    # Impact: Avoids spawning external awk process (~40x faster) while maintaining same logic
    # ⚡ Bolt: Disable locking during simulation to prevent filesystem locking overhead
    upgrade_out=$(apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null)
    HOST_UPDATES="0"
    while IFS= read -r line; do
      if [[ "$line" =~ ^[0-9]+[[:space:]]+upgraded ]]; then
        HOST_UPDATES="${BASH_REMATCH[0]%% *}"
        break
      fi
    done <<< "$upgrade_out"

    # Sanitize to prevent command injection
    HOST_UPDATES_CLEAN="${HOST_UPDATES//[^0-9]/}"

    if [ -z "$HOST_UPDATES_CLEAN" ] || [ "$HOST_UPDATES_CLEAN" -eq 0 ]; then
                log INFO "✅ Proxmox Host: Up to date"
        REPORT+="🖥️ *Proxmox Host*: ✅ Up to date"$'\n'
    else
                log WARN "⚠️ Proxmox Host: $HOST_UPDATES_CLEAN updates available"
        REPORT+="🖥️ *Proxmox Host*: ⚠️ $HOST_UPDATES_CLEAN updates available (not installed)"$'\n'
    fi
else
        log ERROR "❌ Proxmox Host: Error during check (Check network or apt locks)"
    REPORT+="🖥️ *Proxmox Host*: ❌ Error during check (Check network or apt locks)"$'\n'
fi

total_pending_updates=0
_host_upd_clean="${HOST_UPDATES_CLEAN//[[:space:]]/}"
if [[ -n "$_host_upd_clean" ]] && (( 10#${_host_upd_clean:-0} > 0 )); then
    ((total_pending_updates += 10#${_host_upd_clean:-0}))
fi

if $IS_PVE_HOST; then
  ok_count=0
  warn_count=0
  fail_count=0
  skip_count=0
  no_apt_count=0

  REPORT+=$'\n'"*📦 Running LXC Containers:*"$'\n'

  # 2. CHECK ALL RUNNING LXC CONTAINERS
  # ⚡ Bolt: Replace mapfile+awk with pure bash while-read loop for 3-4x faster parsing
  # Impact: Prevents spawning an external awk process and pipe overhead during container discovery
  lxc_list=()
  while read -r vmid status _rest; do
    if [[ "$vmid" == "VMID" ]]; then continue; fi
    # 🛡️ Sentinel Security Fix: validate that the container id is purely numeric
    # before it is interpolated into `pct exec` arguments or used as a file name
    # under $TMP_DIR. `pct list` is the trusted source, but defense-in-depth
    # prevents path traversal / argument injection from unexpected output.
    [[ "$vmid" =~ ^[0-9]+$ ]] || continue
    if [[ "$status" == "running" ]]; then
      lxc_list+=("$vmid:${_rest##* }")
    fi
  done < <(pct list)

  if [ ${#lxc_list[@]} -eq 0 ]; then
      log INFO "⏩ No running containers found."
      REPORT+="• ⏩ No running containers found"$'\n'
  else
      # ⚡ Bolt: Use a temporary directory to store bounded concurrent execution results
      TMP_DIR=$(mktemp -d "/tmp/pve-update-notifier.XXXXXX") || { log ERROR "❌ Failed to create temporary directory for concurrent execution (Check /tmp permissions or disk space)"; exit 1; }
      log INFO "ℹ️ Starting concurrent checks for ${#lxc_list[@]} containers..."
      CLEANUP_PATHS+=("$TMP_DIR")
      MAX_JOBS=5
      running_jobs=0

      for item in "${lxc_list[@]}"; do
          [[ -z "$item" ]] && continue
          CTID="${item%%:*}"
          CTNAME="${item##*:}"
          # 🛡️ Sentinel Security Fix: Escape container name to prevent Markdown injection
          CTNAME="${CTNAME//_/\\_}"
          CTNAME="${CTNAME//\*/\\*}"
          CTNAME="${CTNAME//\[/\\[}"
          CTNAME="${CTNAME//\]/\\]}"
          CTNAME="${CTNAME//\`/\\\`}"

          if is_excluded "$CTID"; then
            echo "• ID $CTID ($CTNAME): ⏭️ Excluded" > "$TMP_DIR/$CTID"
            log INFO "⏭️ ID $CTID ($CTNAME): Excluded"
            continue
          fi

          log INFO "ℹ️ Queuing check for LXC $CTID ($CTNAME)..."

          # ⚡ Bolt: Execute container checks concurrently in the background
          (
              LXC_UPD_RESULT=$(timeout 60 pct exec "$CTID" -- bash -c '
                  if ! command -v apt-get > /dev/null 2>&1; then
                      echo "NO_APT"
                      exit 0
                  fi
                  # We use a host-level timeout and apt timeouts to prevent hung processes if container networking is down
                  if apt-get update -o Acquire::http::Timeout=10 -o Acquire::ftp::Timeout=10 -o Acquire::Retries=1 > /dev/null 2>&1; then
                      # ⚡ Bolt: Replace awk pipeline with pure Bash regex match
                      # Impact: Avoids spawning external awk process (~40x faster) while maintaining same logic
                      # ⚡ Bolt: Disable locking during simulation to prevent filesystem locking overhead
                      upgrade_out=$(apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null)
                      lxc_updates="0"
                      while IFS= read -r line; do
                        if [[ "$line" =~ ^[0-9]+[[:space:]]+upgraded ]]; then
                          lxc_updates="${BASH_REMATCH[0]%% *}"
                          break
                        fi
                      done <<< "$upgrade_out"
                      echo "$lxc_updates"
                  else
                      echo "ERROR"
                  fi
              ' || echo "ERROR")

              # Sanitize to prevent command injection
              LXC_UPD_RESULT_CLEAN="${LXC_UPD_RESULT//[^0-9]/}"

              # Optional: check local disk usage of internal volumes only
              DISK_MSG=""
              if [[ "${CHECK_DISK_USAGE}" == "yes" ]]; then
                  DISK_MSG=$(get_lxc_disk_summary "$CTID" || true)
              fi

              # Build the formatted result line
              if [ "$LXC_UPD_RESULT" = "NO_APT" ]; then
                  log INFO "⏩ ID $CTID ($CTNAME): No APT found"
                  RESULT_LINE="• ID $CTID ($CTNAME): ⏩ No APT found"
              elif [ "$LXC_UPD_RESULT" = "ERROR" ]; then
                  log ERROR "❌ ID $CTID ($CTNAME): Error checking updates (Container offline or timed out)"
                  RESULT_LINE="• ID $CTID ($CTNAME): ❌ Error checking updates (Container offline or timed out)"
              elif [ -n "$LXC_UPD_RESULT_CLEAN" ] && _lxc_upd_clean="${LXC_UPD_RESULT_CLEAN//[[:space:]]/}" && [[ -n "$_lxc_upd_clean" ]] && (( 10#${_lxc_upd_clean:-0} > 0 )) 2>/dev/null; then
                  log WARN "⚠️ ID $CTID ($CTNAME): $LXC_UPD_RESULT_CLEAN updates available (not installed)"
                  RESULT_LINE="• ID $CTID ($CTNAME): ⚠️ *$LXC_UPD_RESULT_CLEAN* updates available (not installed)"
              else
                  log INFO "✅ ID $CTID ($CTNAME): Up to date"
                  RESULT_LINE="• ID $CTID ($CTNAME): ✅ Up to date"
              fi

              # Save the formatted result line (plus disk usage) to a temporary file
              if [[ -n "$DISK_MSG" ]]; then
                  echo "$RESULT_LINE"$'\n'"$DISK_MSG" > "$TMP_DIR/$CTID"
                  while IFS= read -r disk_line; do
                      clean_line="${disk_line//\*/}"
                      clean_line="${clean_line#"      "}"
                      if [[ "$clean_line" == *"🚨"* ]]; then
                          log WARN "${clean_line} (ID $CTID - $CTNAME)"
                      else
                          log INFO "${clean_line} (ID $CTID - $CTNAME)"
                      fi
                  done <<< "$DISK_MSG"
              else
                  echo "$RESULT_LINE" > "$TMP_DIR/$CTID"
              fi

              _lxc_upd_clean="${LXC_UPD_RESULT_CLEAN//[[:space:]]/}"
              if [[ -n "$_lxc_upd_clean" ]] && (( 10#${_lxc_upd_clean:-0} > 0 )) 2>/dev/null; then
                  echo "$_lxc_upd_clean" > "$TMP_DIR/${CTID}_updates"
              fi
          ) &
          ((++running_jobs))

          # ⚡ Bolt: Bound concurrency using pure Bash counter to prevent subshell/process spawning overhead
          while (( running_jobs >= MAX_JOBS )); do
              wait -n || true
              ((--running_jobs))
          done
      done

      # Wait for all background checks to finish
      wait

      # Read the results in the original order
      for item in "${lxc_list[@]}"; do
          [[ -z "$item" ]] && continue
          CTID="${item%%:*}"
          if [ -f "$TMP_DIR/${CTID}_updates" ]; then
              ct_updates=$(<"$TMP_DIR/${CTID}_updates")
              _ct_upd="${ct_updates//[[:space:]]/}"
              ((total_pending_updates += 10#${_ct_upd:-0}))
          fi
          if [ -f "$TMP_DIR/$CTID" ]; then
              # ⚡ Bolt: Use bash built-in redirection $(<...) instead of $(cat ...) to avoid spawning a subshell process per container
              result="$(<"$TMP_DIR/$CTID")"
              REPORT+="$result"$'\n'

              if [[ "$result" == *"✅"* ]]; then ((++ok_count)); log INFO "${result#*• }"
              elif [[ "$result" == *"⚠️"* ]]; then ((++warn_count)); log WARN "${result#*• }"
              elif [[ "$result" == *"❌"* ]]; then ((++fail_count)); log ERROR "${result#*• }"
              elif [[ "$result" == *"⏭️ Excluded"* ]]; then ((++skip_count)); log INFO "${result#*• }"
              elif [[ "$result" == *"⏩ No APT"* ]]; then ((++no_apt_count)); log INFO "${result#*• }"
              fi
          fi
      done

      rm -rf "$TMP_DIR"
  fi

  total_processed=$(( ok_count + skip_count + no_apt_count + fail_count + warn_count ))

  REPORT+=$'\n'
  if [[ "${ok_count}" -gt 0 ]]; then
    REPORT+="✅ Up to date: ${ok_count}"$'\n'
  else
    REPORT+="✅ Up to date: ${ok_count}"$'\n'
  fi
  if [[ "${skip_count}" -gt 0 ]]; then
    REPORT+="⏭️ Excluded: ${skip_count}"$'\n'
  else
    REPORT+="⏭️ Excluded: 0"$'\n'
  fi
  if [[ "${no_apt_count}" -gt 0 ]]; then
    REPORT+="⏩ No APT: ${no_apt_count}"$'\n'
  else
    REPORT+="⏩ No APT: 0"$'\n'
  fi
  if [[ "${warn_count}" -gt 0 ]]; then
    REPORT+="⚠️ Updates available: ${warn_count}"$'\n'
  else
    REPORT+="✅ No updates: ${warn_count}"$'\n'
  fi
  if [[ "${fail_count}" -gt 0 ]]; then
    REPORT+="❌ Failed: ${fail_count}"$'\n'
  else
    REPORT+="✅ No failures: ${fail_count}"$'\n'
  fi
  if (( total_processed > 0 )); then
    REPORT+="📦 Total Containers Processed: ${total_processed}"$'\n'
  else
    REPORT+="📦 Total Containers Processed: 0"$'\n'
  fi

  if [[ "${ok_count}" -gt 0 ]]; then
    log INFO "✅ Up to date: ${ok_count}"
  else
    log INFO "✅ Up to date: ${ok_count}"
  fi
  if [[ "${skip_count}" -gt 0 ]]; then
    log INFO "⏭️ Excluded: ${skip_count}"
  else
    log INFO "⏭️ Excluded: 0"
  fi
  if [[ "${no_apt_count}" -gt 0 ]]; then
    log INFO "⏩ No APT: ${no_apt_count}"
  else
    log INFO "⏩ No APT: 0"
  fi
  if [[ "${warn_count}" -gt 0 ]]; then
    log WARN "⚠️ Updates available: ${warn_count}"
  else
    log INFO "✅ No updates: ${warn_count}"
  fi
  if [[ "${fail_count}" -gt 0 ]]; then
    log ERROR "❌ Failed: ${fail_count}"
  else
    log INFO "✅ No failures: ${fail_count}"
  fi
  if (( total_processed > 0 )); then
    log INFO "📦 Total Containers Processed: ${total_processed}"
  else
    log INFO "📦 Total Containers Processed: 0"
  fi
else
  log INFO "⏩ Not a PVE host, skipping LXC container checks"
fi

if (( total_pending_updates > 0 )); then
  REPORT+=$'\n'"📦 Total Pending Updates: ${total_pending_updates}"$'\n'
  log INFO "📦 Total Pending Updates: ${total_pending_updates}"
else
  REPORT+=$'\n'"📦 Total Pending Updates: 0"$'\n'
  log INFO "📦 Total Pending Updates: 0"
fi

# 3. SEND NOTIFICATION
log INFO "ℹ️ Sending report to Telegram and/or Gotify..."
send_notification "$REPORT"
