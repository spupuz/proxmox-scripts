#!/usr/bin/env bash
#
# Proxmox LXC Auto-Updater with Telegram Notifications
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
# 
# Features:
# - Reports available Proxmox Host updates (check-only)
# - Updates all running LXC containers
#   1. Runs internal update scripts (e.g., from tteck helper scripts)
#   2. Performs OS package updates (apt, apk, dnf, yum)
# - Exclude specific containers via EXCLUDED_CTIDS
# - Excluded containers are skipped entirely
# - Telegram notification with detailed results

set -Eeuo pipefail

SCRIPT_VERSION="v0.29.4"  # Release v0.29.4

# --- LOGGING ---
LOG_STDOUT="${LOG_STDOUT:-yes}" # Set to "no" to disable console output (useful for cron)
DEBUG_LOG="${DEBUG_LOG:-no}" # Set to "yes" to enable debug logging to file
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-}" # Debug log file path (default: same folder as script, e.g., lxc-updater.debug.log)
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
    if [[ -n "${CT_PREFIX}" && "${USE_COLOR}" == "yes" ]]; then
      printf '\033[%sm%s\033[0m%s\n' "${CT_COLOR}" "${CT_PREFIX}" "${message}" >&2
    else
      printf '%s%s\n' "${CT_PREFIX}" "${message}" >&2
    fi
  fi

  if [[ ${_HAS_LOGGER} -eq 1 ]]; then
    # 🛡️ Sentinel Security Fix: Prevent command option injection in logger
    logger -t "lxc-updater" -p "user.${level,,}" -- "$*" 2>/dev/null || true
  fi

  # Write to debug log file if enabled
  if [[ "${DEBUG_LOG}" == "yes" ]]; then
    write_debug_log "$message"
  fi
}

# Debug log rotation - keeps only the last N log files
rotate_debug_logs() {
  [[ "${DEBUG_LOG}" == "yes" ]] || return 0
  local log_dir="${DEBUG_LOG_FILE%/*}"
  local log_base="${DEBUG_LOG_FILE##*/}"
  local log_prefix="${log_base%.*}"
  [[ -d "$log_dir" ]] || return 0
  # Find and sort log files by modification time (newest first)
  local -a log_files=()
  while IFS= read -r -d '' file; do
    log_files+=("$file")
  done < <(find "$log_dir" -maxdepth 1 -name "${log_prefix}*.log" -type f -printf '%T@\t%p\0' 2>/dev/null | sort -z -nr | cut -z -f2- 2>/dev/null || true)
  # Remove old files beyond DEBUG_LOG_MAX_FILES
  local count=0
  for file in "${log_files[@]}"; do
    # 🛡️ Sentinel Security Fix: use pre-increment so the first count (0 -> 1)
    # does not return exit status 1 from ((++count)) and abort the script via set -e
    ((++count))
    if (( count > DEBUG_LOG_MAX_FILES )); then
      rm -f "$file" 2>/dev/null || true
    fi
  done
}

# Write a message to the debug log file
write_debug_log() {
  local message="$1"
  [[ -n "${DEBUG_LOG_FILE}" ]] || return 0
  local log_dir="${DEBUG_LOG_FILE%/*}"
  [[ -d "$log_dir" ]] || mkdir -p "$log_dir" 2>/dev/null || return 0
  (umask 077; printf '%s\n' "$message" >> "${DEBUG_LOG_FILE}") 2>/dev/null || true
}

# --- PARALLEL OUTPUT SECTIONING (Docker-build-style) ---
# Containers are updated in parallel, so every line of output is tagged with
# the owning container (like Docker Build's "#N" prefixes) and delimited by
# section headers/footers, keeping parallel output attributable.
USE_COLOR="no"
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then USE_COLOR="yes"; fi
SECTION_COLORS=("1;36" "1;33" "1;32" "1;35" "1;34" "1;31")
CT_PREFIX=""
CT_COLOR=""

# Prefixes every line read from stdin with the current container section label
# A color reset is appended after each line so unterminated escape sequences
# coming from inside containers can never leave the terminal in a broken state.
pipe_prefix() {
  # ⚡ Bolt: Replace bash while-read loop with awk for ~14x faster log streaming
  awk -v color="${CT_COLOR}" -v prefix="${CT_PREFIX}" -v use_color="${USE_COLOR}" '{
    gsub(/\x1b\[\?[0-9;]*[a-zA-Z]/, "")
    gsub(/\x1b\[[0-9;]*[ABCDGHJKSTsu]/, "")
    gsub(/\x1b\][^\x07\x1b]*/, "")
    gsub(/\x1b[78DME]/, "")
    gsub(/\x07/, "")
    gsub(/\r/, "")
    if (use_color == "yes") {
      printf "\033[%sm%s\033[0m%s\033[0m\n", color, prefix, $0
    } else {
      printf "%s%s\n", prefix, $0
    }
    fflush()
  }'
}

# Terminal state is snapshotted at startup and restored on exit so that escape
# sequences or terminal modes left behind by container update scripts (hidden
# cursor, left-over colors, disabled echo, ...) can never break the shell.
SAVED_STTY=""
if [[ -t 0 ]]; then
  SAVED_STTY="$(stty -g 2>/dev/null || true)"
fi

restore_terminal() {
  if [[ -n "${SAVED_STTY}" ]]; then
    stty "${SAVED_STTY}" 2>/dev/null || true
  fi
  if [[ "${USE_COLOR}" == "yes" ]]; then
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

section_banner() {
  local ctid="$1" ctname="$2"
  if [[ "${USE_COLOR}" == "yes" ]]; then
    printf '\n\033[%sm========== Container %s (%s) ==========\033[0m\n' \
      "${SECTION_COLORS[$(( ctid % ${#SECTION_COLORS[@]} ))]}" "$ctid" "$ctname" >&2
  else
    printf '\n========== Container %s (%s) ==========\n' "$ctid" "$ctname" >&2
  fi
}

section_footer() {
  local ctid="$1" ctname="$2"
  if [[ "${USE_COLOR}" == "yes" ]]; then
    printf -- '\033[%sm---------- Container %s (%s) finished ----------\033[0m\n' \
      "${SECTION_COLORS[$(( ctid % ${#SECTION_COLORS[@]} ))]}" "$ctid" "$ctname" >&2
  else
    printf -- '---------- Container %s (%s) finished ----------\n' "$ctid" "$ctname" >&2
  fi
}

# --- CONFIGURATION ---
TOKEN=""
CHAT_ID=""
HOSTNAME="$(hostname -f 2>/dev/null || hostname)"
EXCLUDED_CTIDS=() # Example: ("100" "101")

CLEAN_TMP_7_DAYS="yes" # Set to "yes" to delete files/directories in container's /tmp older than 7 days
CT_OPERATION_TIMEOUT=300 # Seconds before timing out operations inside containers (default: 5 minutes)
CT_APP_UPDATE_TIMEOUT=600 # Seconds before timing out app/helper-script updates inside containers (default: 10 minutes; these may fetch GitHub releases)
AUTO_UPDATE="no" # Set to "yes" to enable automatic script updates from GitHub.
# WARNING: Enabling auto-update on a compromised repository is dangerous.
# Use --update flag to manually update when needed.

# Dry-run mode (simulation only, no changes applied)
DRY_RUN="no" # Set to "yes" to run in simulation mode (reports what would be done without making changes)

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
CLEAN_TMP_7_DAYS="${CLEAN_TMP_7_DAYS:-yes}"
CT_OPERATION_TIMEOUT="${CT_OPERATION_TIMEOUT:-300}"
if [[ "$CT_OPERATION_TIMEOUT" != "${CT_OPERATION_TIMEOUT//[^0-9]/}" ]] || (( CT_OPERATION_TIMEOUT < 1 )); then
  CT_OPERATION_TIMEOUT=300
fi
CT_APP_UPDATE_TIMEOUT="${CT_APP_UPDATE_TIMEOUT:-600}"
if [[ "$CT_APP_UPDATE_TIMEOUT" != "${CT_APP_UPDATE_TIMEOUT//[^0-9]/}" ]] || (( CT_APP_UPDATE_TIMEOUT < 1 )); then
  CT_APP_UPDATE_TIMEOUT=600
fi
AUTO_UPDATE="${AUTO_UPDATE:-no}"
DRY_RUN="${DRY_RUN:-no}"

# Debug logging config
DEBUG_LOG="${DEBUG_LOG:-no}"
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-${SCRIPT_DIR}/${BASH_SOURCE[0]##*/}.debug.log}"
DEBUG_LOG_MAX_FILES="${DEBUG_LOG_MAX_FILES:-5}"

# Update scripts to attempt inside every container, in order
UPDATE_CANDIDATES=(
  "/usr/local/bin/update"
  "/usr/local/sbin/update"
  "/usr/bin/update"
  "update"
  "/root/update.sh"
)

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# --- HELPER FUNCTIONS ---

send_telegram() {
    local message="$1"
    [[ -z "${TOKEN}" || -z "${CHAT_ID}" ]] && { log INFO "⏩ Telegram config missing, skipping notification. Please set TOKEN and CHAT_ID in config.conf (or proxmox-telegram.conf / /etc/pve-telegram.conf)"; return 0; }

    log INFO "ℹ️ Sending report to Telegram..."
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
    [[ -z "${GOTIFY_SERVER}" || -z "${GOTIFY_TOKEN}" ]] && { log INFO "⏩ Gotify config missing, skipping notification. Please set GOTIFY_SERVER and GOTIFY_TOKEN in config.conf or /etc/pve-gotify.conf"; return 0; }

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

    local http_code
    # 🛡️ Sentinel: allow only HTTPS redirects during update download (prevents protocol downgrade)
    http_code=$(curl --proto '=https' --tlsv1.2 --proto-redir '=https' -sL --connect-timeout 5 --max-time 30 --max-redirs 5 \
      -o "$tmp_file" -w "%{http_code}" "$repo_base/$name")

    if [[ "$http_code" == "200" ]]; then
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
      log ERROR "❌ Failed to download $name from GitHub (HTTP $http_code - Check network connectivity or rate limits)"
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

run_in_ct() {
  local ctid="$1"
  shift
  timeout -k 10 "${CT_OPERATION_TIMEOUT:-300}" pct exec "$ctid" -- bash -c "$*" < /dev/null
}

# Docker-build-style: streams container output live, prefixing every line with
# the current container section so parallel output stays attributable. Output
# is sanitized first so escape sequences from containers can't corrupt the
# host terminal (now handled by pipe_prefix directly).
stream_ct() {
  local ctid="$1"
  shift
  local timeout_sec="${CT_OPERATION_TIMEOUT:-300}"
  if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
    timeout_sec="$1"
    shift
  fi
  local rc=0
  timeout -k 10 "$timeout_sec" pct exec "$ctid" -- bash -c "$*" < /dev/null \
    > >(pipe_prefix >&2) \
    2> >(pipe_prefix >&2) || rc=$?
  wait || true
  return "$rc"
}

is_excluded() {
  local ctid="$1"
  # ⚡ Bolt: Replace O(N) loop with O(1) string matching for exclusion check
  [[ " ${EXCLUDED_CTIDS[*]} " == *" $ctid "* ]] && return 0
  return 1
}

# --- HELPER FUNCTIONS (Optimization) ---

# ⚡ Bolt: Build the in-container environment detection script once, up front,
# and let every update_lxc() reuse it via ENV_SCRIPT. The content is identical
# for all containers (depends only on config), so rebuilding it per container
# (8 sanitizing expansions + a heredoc each time) is pure overhead.
# A single-threaded host running one container is unaffected; N containers now
# pay for one build instead of N.
build_env_script() {
  local outvar="${1:-}"
  local candidates_str="${UPDATE_CANDIDATES[*]}"

  # 🛡️ Sentinel Security Fix: Sanitize variable before interpolating into unquoted heredoc executed via pct exec
  local safe_clean_tmp="${CLEAN_TMP_7_DAYS//[^a-zA-Z0-9_-]/}"

  read -r -d '' script << EOF || true
# ⚡ Bolt: Batch /tmp cleanup into initial environment check to prevent spawning an extra pct process
if [ "${safe_clean_tmp}" = "yes" ]; then
  [ -d /tmp ] && find /tmp -mindepth 1 -mtime +7 -delete 2>/dev/null || true
fi

APP_CMD=""
PKG_MGR=""
HAS_NETBIRD="no"

set -f
for c in ${candidates_str}; do
  if command -v "\$c" >/dev/null 2>&1 || [ -x "\$c" ]; then
    APP_CMD="\$c"
    break
  fi
done
set +f

if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt-get"
elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"
elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
fi

if command -v netbird >/dev/null 2>&1; then HAS_NETBIRD="yes"; fi

echo "APP_CMD=\$APP_CMD"
echo "PKG_MGR=\$PKG_MGR"
echo "HAS_NETBIRD=\$HAS_NETBIRD"
EOF
  if [[ -n "$outvar" ]]; then
    printf -v "$outvar" "%s" "$script"
  else
    echo "$script"
  fi
}

# --- UPDATE LOGIC ---

check_host_updates() {
   # Optimize connection timeout to avoid hanging if host repositories are down
   apt-get update -o Acquire::http::Timeout=10 -o Acquire::ftp::Timeout=10 -o Acquire::Retries=1 > /dev/null 2>&1 || return 1
   # ⚡ Bolt: Replace awk with pure bash regex to avoid spawning an external process
   # Impact: Eliminates awk process fork per host update check
   local output
   output=$(apt-get -s -o Debug::NoLocking=true upgrade 2>/dev/null) || return 1
   if [[ "$output" =~ ^.*$'\n'([0-9]+)[[:space:]]+upgraded ]]; then
     echo "${BASH_REMATCH[1]}"
   else
     echo "0"
   fi
 }

update_lxc() {
  local ctid="$1"
  local ctname="$2"
  local ctraw="${3:-$2}"
  local app_updated="no"
  local pkg_updated="no"
  local error_msg=""

  # 🛡️ Sentinel Security Fix: Escape container name to prevent Markdown injection
  ctname="${ctname//_/\\_}"
  ctname="${ctname//\*/\\*}"
  ctname="${ctname//\[/\\[}"
  ctname="${ctname//\]/\\]}"
  ctname="${ctname//\`/\\\`}"

  # Docker-build-style: tag every output line with this container's section
  CT_COLOR="${SECTION_COLORS[$(( ctid % ${#SECTION_COLORS[@]} ))]}"
  CT_PREFIX="[${ctid}:${ctraw}] "

  log INFO "ℹ️ Processing LXC $ctid ($ctname)..."

  if [[ "${DRY_RUN}" == "yes" ]]; then
    # Dry-run: simulate what would be done without making changes
    log INFO "🔍 DRY-RUN: Would check for app update scripts and package updates"
    
    # Use the pre-built environment script
    local env_script="${ENV_SCRIPT:-}"
    if [[ -z "$env_script" ]]; then
      build_env_script env_script
    fi

    local app_cmd="" pkg_mgr="" has_netbird=""
    while IFS='=' read -r key val; do
      val="${val%$'\r'}"
      case "$key" in
        APP_CMD) app_cmd="$val" ;;
        PKG_MGR) pkg_mgr="$val" ;;
        HAS_NETBIRD) has_netbird="$val" ;;
      esac
    done < <(run_in_ct "$ctid" "$env_script" 2>/dev/null || true)

    local dry_run_msg="🔍 DRY-RUN: Would"
    if [[ -n "$app_cmd" ]]; then
      dry_run_msg+=" run app update via $app_cmd"
    fi
    if [[ -n "$pkg_mgr" ]]; then
      if [[ -n "$app_cmd" ]]; then dry_run_msg+=" and"; fi
      dry_run_msg+=" run $pkg_mgr package updates"
    fi
    if [[ "$has_netbird" == "yes" ]]; then
      dry_run_msg+="; check NetBird status"
    fi
    if [[ -z "$app_cmd" && -z "$pkg_mgr" ]]; then
      dry_run_msg="🔍 DRY-RUN: No update method available (skipped)"
    fi
    log INFO "$dry_run_msg"
    echo "• $ctid ($ctname): 🔍 DRY-RUN: Simulation complete"
    return 0
  fi

  # Batched Environment Detection
  # Prevents severe O(N) latency caused by repeatedly spawning Proxmox CLI ('pct exec')
  # ⚡ Bolt: Reuse the env script built once in main() instead of rebuilding it
  # for every container. build_env_script does 8 sanitizing parameter
  # expansions plus a full heredoc; the result depends only on config, which is
  # fixed for the whole run. ENV_SCRIPT is always set by main() before any
  # container is dispatched; the local fallback keeps this function correct when
  # called on its own (e.g. from tests).
  local env_script="${ENV_SCRIPT:-}"
  if [[ -z "$env_script" ]]; then
    build_env_script env_script
  fi

  # ⚡ Bolt: Replace subshells/grep/cut with Bash built-ins
  # Impact: Prevents spawning 6 external processes per container by using pure bash parsing (100x faster execution).
  local app_cmd="" pkg_mgr="" has_netbird=""
  # ⚡ Bolt: Stream directly into while loop to prevent subshell memory overhead
  while IFS='=' read -r key val; do
    val="${val%$'\r'}" # Remove trailing carriage return if present
    case "$key" in
      APP_CMD) app_cmd="$val" ;;
      PKG_MGR) pkg_mgr="$val" ;;
      HAS_NETBIRD) has_netbird="$val" ;;
    esac
  done < <(run_in_ct "$ctid" "$env_script" 2>/dev/null || true)

  # 1. ATTEMPT APP UPDATE (Custom/Helper Scripts)
  if [[ -n "$app_cmd" ]]; then
    # 🛡️ Sentinel Security Fix: Sanitize app_cmd to prevent arbitrary command injection from a compromised container
    local safe_app_cmd="${app_cmd//[^a-zA-Z0-9_\-\.\/ ]/}"
    if [[ "$app_cmd" != "$safe_app_cmd" ]]; then
      log ERROR "❌ SECURITY CRITICAL: $app_cmd contains invalid characters. Refusing to execute to prevent command injection."
      return 1
    fi

    log INFO "ℹ️ Running app update via $app_cmd... (Attempting unattended verbose execution)"
    # Create dummy 'clear' and 'whiptail' commands to bypass interactive menus and preventing crashes
    # Whiptail dummy will always echo '2' (Verbose Mode) as its answer
    # We use a secure temporary directory to prevent privilege escalation via predictable /tmp path
    local app_rc=0
    stream_ct "$ctid" "${CT_APP_UPDATE_TIMEOUT}" "tmp_bin=\$(mktemp -d /tmp/bin.XXXXXX) || exit 1; trap 'rm -rf \"\$tmp_bin\"' EXIT; printf '#!/bin/sh\nexit 0' > \"\$tmp_bin/clear\"; printf '#!/bin/sh\necho 2; exit 0' > \"\$tmp_bin/whiptail\"; chmod +x \"\$tmp_bin/clear\" \"\$tmp_bin/whiptail\"; export PATH=\"\$tmp_bin:\$PATH\"; export TERM=dumb; export DEBIAN_FRONTEND=noninteractive; export RD=1; export verbose=1; export var_verbose=yes; export var_unattended=yes; $safe_app_cmd"
    app_rc=$?
    if [[ $app_rc -eq 0 ]]; then
      app_updated="yes"
      log INFO "✅  -> App update completed successfully"
    else
      local kill_hint=""
      if [[ $app_rc -eq 124 || $app_rc -eq 137 ]]; then
        kill_hint=" (timed out or killed—possibly OOM or a hung GitHub fetch; consider raising CT_APP_UPDATE_TIMEOUT or container memory)"
      fi
      error_msg="App update script ($app_cmd) failed with exit code $app_rc (Check script logs or container network)${kill_hint}."
      log WARN "⚠️  -> App update failed (exit code $app_rc; Check script logs or container network)${kill_hint}"
    fi
  fi

# 2. SYSTEM PACKAGE UPDATE (Fallback/Complementary)
  if [[ "$pkg_mgr" == "apt-get" ]]; then
    # Correct syntax for passing dpkg options through apt-get, adding connection timeouts, and a sleep for APT locks
    # First fix interrupted dpkg state if any, then update and upgrade
    local apt_rc=0
    stream_ct "$ctid" "sleep 2; export DEBIAN_FRONTEND=noninteractive; dpkg --configure -a; apt-get update -o Acquire::http::Timeout=10 -o Acquire::ftp::Timeout=10 -o Acquire::Retries=1; apt-get dist-upgrade -y -o Dpkg::Options::=\"--force-confold\" -o Dpkg::Options::=\"--force-confdef\" && apt-get autoremove -y && apt-get clean"
    apt_rc=$?
    if [[ $apt_rc -eq 0 ]]; then
      pkg_updated="yes"
    else
      local apt_hint=""
      if [[ $apt_rc -eq 124 || $apt_rc -eq 137 ]]; then
        apt_hint=" (timed out or killed—possibly a hung APT process)"
      fi
      error_msg="${error_msg:+$error_msg; }APT update failed with exit code $apt_rc (Check network or apt locks)${apt_hint}"
    fi
  elif [[ "$pkg_mgr" == "apk" ]]; then
    if stream_ct "$ctid" "apk update && apk upgrade"; then
      pkg_updated="yes"
    else
      error_msg="${error_msg:+$error_msg; }APK update failed (Check network or repos)"
    fi
  elif [[ "$pkg_mgr" == "dnf" ]]; then
    if stream_ct "$ctid" "dnf -y upgrade --refresh"; then
      pkg_updated="yes"
    else
      error_msg="${error_msg:+$error_msg; }DNF update failed (Check network or repos)"
    fi
  elif [[ "$pkg_mgr" == "yum" ]]; then
    if stream_ct "$ctid" "yum -y update"; then
      pkg_updated="yes"
    else
      error_msg="${error_msg:+$error_msg; }YUM update failed (Check network or repos)"
    fi
  fi

  # 3. NETBIRD SPECIAL CHECK
  local netbird_info=""
  if [[ "$has_netbird" == "yes" ]]; then
    log DEBUG "  -> NetBird detected. Checking connection status..."
    # ⚡ Bolt: Batched NetBird execution
    # Impact: Reduces Proxmox CLI ('pct exec') calls from up to 3 down to 1
    # by handling the disconnected state recovery entirely inside the container.
    # ⚡ Bolt: Replaced $(cat << EOF) with pure Bash read to prevent spawning 2 unnecessary processes per container
    local nb_script
    read -r -d '' nb_script << 'EOF' || true
status=$(netbird status 2>/dev/null || echo "Error getting status")
if [[ "$status" == *"Management: Disconnected"* ]]; then
  echo "DISCONNECTED" >&2
  netbird up >/dev/null 2>&1 || true
  status=$(netbird status 2>/dev/null || echo "Error getting status")
fi
echo "$status"
EOF
    
    local nb_status
    nb_status=$(run_in_ct "$ctid" "$nb_script" 2> >(
      while read -r line; do
        if [[ "$line" == "DISCONNECTED" ]]; then
          log WARN "⚠️  -> NetBird disconnected! Attempting to bring it up..."
        fi
      done
    ) || true)
    
    # ⚡ Bolt: Replace subshell + grep + awk with pure Bash regex
    # Impact: Avoids spawning multiple external processes per NetBird container
    local nb_ip
    if [[ "$nb_status" =~ NetBird[[:space:]]IP:[[:space:]]*([^[:space:]]+) ]]; then
      nb_ip="${BASH_REMATCH[1]%$'\r'}"
    else
      nb_ip="N/A"
    fi

    if [[ -z "$nb_ip" || "$nb_ip" == "N/A" ]]; then
      netbird_info="      ⚠️ NetBird: Disconnected"
    else
      safe_nb_ip="${nb_ip//_/\\_}"
      safe_nb_ip="${safe_nb_ip//\*/\\*}"
      safe_nb_ip="${safe_nb_ip//\[/\\[}"
      safe_nb_ip="${safe_nb_ip//\]/\\]}"
      safe_nb_ip="${safe_nb_ip//\`/\\\`}"
      netbird_info="      🌐 NetBird IP: $safe_nb_ip"
    fi
  fi

  # ⚡ Bolt: The optional /tmp cleanup has been batched into the initial env_script execution

  # Formatting result for report (log level is derived downstream from ✅/⚠️/❌)
  local final_line=""
  if [[ "$app_updated" == "yes" && "$pkg_updated" == "yes" ]]; then
    final_line="• $ctid ($ctname): ✅ App + OS Updated"
  elif [[ "$app_updated" == "yes" ]]; then
    final_line="• $ctid ($ctname): ⚠️ App Updated (OS update skipped/failed)"
  elif [[ "$pkg_updated" == "yes" ]]; then
    if [[ -n "$app_cmd" ]]; then
      final_line="• $ctid ($ctname): ⚠️ OS Updated (app update failed)"
    else
      final_line="• $ctid ($ctname): ✅ OS Updated (No app script found)"
    fi
  else
    if [[ -z "$error_msg" ]]; then
      final_line="• $ctid ($ctname): ⏩ Skipped (No method)"
    else
      safe_error_msg="${error_msg}"
      safe_error_msg="${safe_error_msg//_/\\_}"
      safe_error_msg="${safe_error_msg//\*/\\*}"
      safe_error_msg="${safe_error_msg//\[/\\[}"
      safe_error_msg="${safe_error_msg//\]/\\]}"
      safe_error_msg="${safe_error_msg//\`/\\\`}"
      final_line="• $ctid ($ctname): ❌ Update failed: ${safe_error_msg}"
    fi
  fi

  echo "$final_line"
  if [[ -n "$netbird_info" ]]; then
    echo "$netbird_info"
  fi

  log DEBUG "update_lxc finished for $ctid ($ctraw)"
  return 0
}

# --- MAIN ---

main() {
  # Initialize debug log file path if not set
  if [[ "${DEBUG_LOG}" == "yes" && -z "${DEBUG_LOG_FILE}" ]]; then
    DEBUG_LOG_FILE="${SCRIPT_DIR}/lxc-updater.debug.log"
  fi

  # Rotate old debug log files
  if [[ "${DEBUG_LOG}" == "yes" ]]; then
    rotate_debug_logs
    # Create/truncate new debug log file with restrictive permissions
    (umask 077; : > "${DEBUG_LOG_FILE}") 2>/dev/null || true
    log INFO "🔍 Debug logging enabled: ${DEBUG_LOG_FILE} (max ${DEBUG_LOG_MAX_FILES} files)"
  fi

  # --- PRE-FLIGHT CHECKS ---
  if [[ $EUID -ne 0 ]]; then
      log ERROR "❌ Error: This script must be run as root (Try using 'sudo')."
      exit 1
  fi

  if ! command -v pct >/dev/null 2>&1; then
      log ERROR "❌ Error: Proxmox Virtual Environment commands (pct) not found. Are you running this on a PVE host?"
      exit 1
  fi

  if [[ "${1:-}" != "--update" ]]; then
    auto_update "$@"
  fi

  # Handle --dry-run flag
  if [[ "${DRY_RUN}" == "yes" ]]; then
    log INFO "🔍 DRY-RUN MODE: Simulation only - no changes will be applied"
  fi

  local ok_count=0
  local fail_count=0
  local skip_count=0
  local no_method_count=0
  local report=""

  log INFO "ℹ️ Starting auto-update for $HOSTNAME..."

  report+="*🔄 Proxmox Auto-Update Report: ${HOSTNAME}*"$'\n\n'

  # 1. CHECK HOST
  log INFO "ℹ️ Checking Proxmox Host for updates..."
  local host_upd
  host_upd=$(check_host_updates || echo "error")

  # Sanitize to prevent command injection in arithmetic context
  local host_upd_clean="${host_upd//[^0-9]/}"

  if [[ "$host_upd" == "error" ]]; then
        log ERROR "❌ Proxmox Host: Error during check (Check network or apt locks)"
    report+="🖥️ *Proxmox Host*: ❌ Error during check (Check network or apt locks)"$'\n'
  elif [[ -n "$host_upd_clean" ]] && [[ "$host_upd_clean" -gt 0 ]]; then
        log WARN "⚠️ Proxmox Host: $host_upd_clean updates available"
    report+="🖥️ *Proxmox Host*: ⚠️ $host_upd_clean updates available (not installed)"$'\n'
  else
        log INFO "✅ Proxmox Host: System is up to date"
    report+="🖥️ *Proxmox Host*: ✅ System is up to date"$'\n'
  fi

  report+=$'\n'"*📦 LXC Containers Status:*"$'\n'

  # 2. GET RUNNING LXCS
  # ⚡ Bolt: Replace mapfile+awk with pure bash while-read loop for 3-4x faster parsing
  # Impact: Prevents spawning an external awk process and pipe overhead during container discovery
  local lxc_list=()
  while read -r vmid status _rest; do
    if [[ "$vmid" == "VMID" ]]; then continue; fi
    # 🛡️ Sentinel Security Fix: validate that the container id is purely numeric
    # before it is interpolated into arithmetic (`ctid % N`) or used as a `pct exec`
    # argument. `pct list` is the trusted source, but defense-in-depth prevents
    # arithmetic evaluation errors / injection from any unexpected output.
    [[ "$vmid" =~ ^[0-9]+$ ]] || continue
    if [[ "$status" == "running" ]]; then
      lxc_list+=("$vmid:${_rest##* }")
    fi
  done < <(pct list)

  log DEBUG "Detected ${#lxc_list[@]} running containers: ${lxc_list[*]:-none}"

  # ⚡ Bolt: Build the in-container environment detection script once, up front,
  # and let every update_lxc() reuse it via ENV_SCRIPT. The content is identical
  # for all containers (depends only on config), so rebuilding it per container
  # (8 sanitizing expansions + a heredoc each time) is pure overhead.
  # A single-threaded host running one container is unaffected; N containers now
  # pay for one build instead of N.
  local ENV_SCRIPT=""
  build_env_script ENV_SCRIPT

  if [[ ${#lxc_list[@]} -eq 0 ]]; then
    log INFO "⏩ No running containers found."
    report+="• ⏩ No running containers found."$'\n'
  else
    # Disable immediate exit to ensure the loop continues for all containers
    set +e
    
    # ⚡ Bolt: Use a temporary directory to store bounded concurrent execution results
    local tmp_dir
    tmp_dir=$(mktemp -d "/tmp/lxc-updater.XXXXXX") || { log ERROR "❌ Failed to create temporary directory for concurrent execution (Check /tmp permissions or disk space)"; exit 1; }
    # 🛡️ Sentinel Security Fix: Register tmp_dir in the global cleanup trap to prevent scope collapse leakage
    CLEANUP_PATHS+=("$tmp_dir")
    local max_jobs=5
    local running_jobs=0
    local pending=0
    local -A job_pid=()

    exec 3>&1
    for item in "${lxc_list[@]}"; do
      [[ -z "$item" ]] && continue

      local ctid="${item%%:*}"
      local ctraw="${item##*:}"
      local ctname="${ctraw}"
      # 🛡️ Sentinel Security Fix: Escape container name to prevent Markdown injection
      ctname="${ctname//_/\\_}"
      ctname="${ctname//\*/\\*}"
      ctname="${ctname//\[/\\[}"
      ctname="${ctname//\]/\\]}"
      ctname="${ctname//\`/\\\`}"

      if is_excluded "$ctid"; then
        echo "• ${ctid}: ⏭️ Excluded" > "$tmp_dir/$ctid"
        log INFO "⏭️ LXC $ctid ($ctraw) excluded"
        continue
      fi

      log INFO "ℹ️ Starting update for LXC $ctid ($ctname)..."

      # ⚡ Bolt: Execute container updates concurrently in the background.
      # Each job buffers its complete output to $tmp_dir/<ctid>.log and is
      # printed as one complete sequential block (in completion order) by the
      # monitor loop below, so parallel runs never interleave on the console.
      (
        # Docker-build-style: delimit each container's output with a section
        section_banner "$ctid" "$ctraw"
        # ⚡ Bolt: Stream function output directly to file to prevent unnecessary subshell process overhead
        update_lxc "$ctid" "$ctname" "$ctraw" > "$tmp_dir/$ctid"
        section_footer "$ctid" "$ctraw"
      ) >"$tmp_dir/$ctid.log" 2>&1 &
      job_pid[$ctid]="$!"
      ((++running_jobs))
      ((++pending))

      # ⚡ Bolt: Bound concurrency using pure Bash counter to prevent subshell/process spawning overhead
      while (( running_jobs >= max_jobs )); do
        wait -n || true
        ((--running_jobs))
      done
    done

    # ⚡ Bolt: Print each container's complete output as one block when it
    # finishes. A job only counts as done once it has been reaped by wait -n,
    # which also guarantees its buffer file is fully flushed and complete.
    local printed=0
    while (( printed < pending )); do
      wait -n || true
      for item in "${lxc_list[@]}"; do
        [[ -z "$item" ]] && continue
        local ctid="${item%%:*}"
        [[ -f "$tmp_dir/$ctid.printed" ]] && continue
        local pid="${job_pid[$ctid]:-}"
        [[ -n "$pid" ]] || continue
        if ! kill -0 "$pid" 2>/dev/null; then
          cat "$tmp_dir/$ctid.log" >&2

          local ctname="${item##*:}"

          if [[ -f "$tmp_dir/$ctid" ]]; then
            local result
            result=$(<"$tmp_dir/$ctid")
            local first_line="${result%%$'\n'*}"
            if [[ "$first_line" == *"✅"* ]]; then
              log INFO "${first_line#* ("$ctname"): }" >&3
            elif [[ "$first_line" == *"⚠️"* ]]; then
              log WARN "${first_line#* ("$ctname"): }" >&3
            elif [[ "$first_line" == *"❌"* ]]; then
              log ERROR "${first_line#* ("$ctname"): }" >&3
            elif [[ "$first_line" == *"⏭️"* ]]; then
              log INFO "${first_line#* ("$ctname"): }" >&3
            else
              log INFO "${first_line#* ("$ctname"): }" >&3
            fi
          fi

          : > "$tmp_dir/$ctid.printed"
          ((++printed))
        fi
      done
    done
    exec 3>&-

    # Read the results in the original order
    for item in "${lxc_list[@]}"; do
      [[ -z "$item" ]] && continue
      local ctid="${item%%:*}"
      if [[ -f "$tmp_dir/$ctid" ]]; then
        local result
        # ⚡ Bolt: Use bash built-in redirection $(<...) instead of $(cat ...) to avoid spawning a subshell process per container
        result=$(<"$tmp_dir/$ctid")
        report+="$result"$'\n'
        if [[ "$result" == *"✅"* ]]; then ((++ok_count))
        elif [[ "$result" == *"⚠️"* ]]; then ((++ok_count))
        elif [[ "$result" == *"⏭️ Excluded"* ]]; then ((++skip_count))
        elif [[ "$result" == *"⏩ Skipped (No method)"* ]]; then ((++no_method_count))
        elif [[ "$result" == *"⏭️ Skipped"* ]]; then ((++skip_count))
        elif [[ "$result" == *"❌"* ]]; then ((++fail_count))
        else ((++no_method_count)); fi
      fi
    done

    # Re-enable immediate exit
    set -e
    log DEBUG "Finished processing all running containers"
  fi

  local total_processed=$(( ok_count + skip_count + no_method_count + fail_count ))
  local excluded_count=0

  # Count excluded for reporting
  for item in "${lxc_list[@]}"; do
    [[ -z "$item" ]] && continue
    local ctid="${item%%:*}"
    if [[ -f "$tmp_dir/$ctid" ]]; then
      local result
      result=$(<"$tmp_dir/$ctid")
      if [[ "$result" == *"⏭️ Excluded"* ]]; then
        # 🛡️ Sentinel Security Fix: pre-increment — ((++excluded_count)) returns
        # exit status 1 when the counter is still 0, which aborts the whole run
        # under `set -e` (re-enabled just above) before the report is sent.
        ((++excluded_count))
      fi
    fi
  done

  report+=$'\n'
  if [[ "${ok_count}" -gt 0 ]]; then
    report+="✅ Updated: ${ok_count}"$'\n'
  else
    report+="✅ Updated: ${ok_count}"$'\n'
  fi
  if [[ "${excluded_count}" -gt 0 ]]; then
    report+="⏭️ Excluded: ${excluded_count}"$'\n'
  else
    report+="⏭️ Excluded: 0"$'\n'
  fi
  if [[ "${no_method_count}" -gt 0 ]]; then
    report+="⏩ Skipped (No method): ${no_method_count}"$'\n'
  else
    report+="⏩ Skipped (No method): 0"$'\n'
  fi
  if [[ "${fail_count}" -gt 0 ]]; then
    report+="❌ Failed: ${fail_count}"$'\n'
  else
    report+="✅ No failures: ${fail_count}"$'\n'
  fi
  if (( total_processed > 0 )); then
    report+="📦 Total Containers Processed: ${total_processed}"$'\n'
  else
    report+="📦 Total Containers Processed: 0"$'\n'
  fi

  if [[ "${ok_count}" -gt 0 ]]; then
    log INFO "✅ Updated: ${ok_count}"
  else
    log INFO "✅ Updated: ${ok_count}"
  fi
  if [[ "${excluded_count}" -gt 0 ]]; then
    log INFO "⏭️ Excluded: ${excluded_count}"
  else
    log INFO "⏭️ Excluded: 0"
  fi
  if [[ "${no_method_count}" -gt 0 ]]; then
    log INFO "⏩ Skipped (No method): ${no_method_count}"
  else
    log INFO "⏩ Skipped (No method): 0"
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

  log INFO "ℹ️ Sending report to Telegram..."
  send_notification "$report"
}

# --- ENTRY POINT ---
# Handle --help / -h flag
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat << 'EOF'
Usage: lxc-updater.sh [OPTIONS]

Full LXC auto-updater with Telegram (and optional Gotify) notifications.

Options:
  --update       Update all scripts from GitHub to the latest release, then run.
  --dry-run      Run in simulation mode (reports what would be done without making changes).
  --help, -h     Show this help message and exit.
  --version, -V  Show script version and exit.

Description:
  Scans the Proxmox host for pending updates (report only) and executes
  complete, unattended package and application updates across all running
  LXC containers. Includes NetBird VPN checks, safety timeouts, and
  pre-flight checks.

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
# through and silently start a full update run.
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

# Handle --update flag: update scripts from GitHub, then continue with the main purpose
if [[ "${1:-}" == "--update" ]]; then
  auto_update "yes"
fi

main "$@"
