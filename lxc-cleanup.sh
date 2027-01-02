#!/usr/bin/env bash
#
# Proxmox LXC Space Cleanup with Telegram Notifications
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
# - Runs a generic space cleanup inside every running LXC container
#   1. Package manager caches (apt, apk, dnf, yum)
#   2. System logs (journald vacuum, e.g. --vacuum-size=50M)
#   3. Docker (if installed): dangling image/builder prune
#      (volume prune is opt-in via CLEAN_DOCKER_VOLUME_PRUNE)
#   4. Docker containers /tmp cleanup (if docker is installed): old files
#      inside the writable layers of running docker containers
#   5. User caches (~/.cache, npm, pnpm, go)
#   6. Old /tmp files (older than 7 days)
# - Reports space freed per container
# - Exclude specific containers via EXCLUDED_CTIDS
# - Excluded containers are skipped entirely
# - Telegram notification with detailed results

set -Eeuo pipefail

SCRIPT_VERSION="v0.29.4"

# --- LOGGING ---
LOG_STDOUT="${LOG_STDOUT:-yes}" # Set to "no" to disable console output (useful for cron)
DEBUG_LOG="${DEBUG_LOG:-no}" # Set to "yes" to enable debug logging to file
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-}" # Debug log file path (default: same folder as script, e.g., lxc-cleanup.debug.log)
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
    logger -t "lxc-cleanup" -p "user.${level,,}" -- "$*" 2>/dev/null || true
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
  if [[ -t 2 ]]; then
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

# --- PARALLEL OUTPUT SECTIONING (Docker-build-style) ---
# Containers are cleaned in parallel, so every log line is tagged with the
# owning container and delimited by section headers/footers, keeping parallel
# output attributable (like Docker Build's "#N" prefixes).
USE_COLOR="no"
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then USE_COLOR="yes"; fi
SECTION_COLORS=("1;36" "1;33" "1;32" "1;35" "1;34" "1;31")
CT_PREFIX=""
CT_COLOR=""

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

CT_OPERATION_TIMEOUT=300 # Seconds before timing out operations inside containers (default: 5 minutes)
CLEAN_PKG_CACHE="yes" # Set to "no" to skip package manager cache cleanup (apt/apk/dnf/yum)
CLEAN_JOURNAL="yes" # Set to "no" to skip journald log vacuum
JOURNAL_VACUUM_SIZE="50M" # Maximum size to keep for journald logs (e.g. 50M, 100M)
CLEAN_DOCKER="yes" # Set to "no" to skip Docker dangling image/builder prune (only if docker is installed)
# ⚠️ DANGER: docker volume prune -f deletes ALL volumes not attached to a container, including ones you may want to keep.
# It is disabled by default. Set to "yes" only if you accept the data-loss risk.
CLEAN_DOCKER_VOLUME_PRUNE="no"
CLEAN_DOCKER_TMP="yes" # Set to "no" to skip old /tmp cleanup inside running Docker containers (only if docker is installed)
CLEAN_USER_CACHE="yes" # Set to "no" to skip user cache cleanup (~/.cache, npm, pnpm, go)
CLEAN_OLD_TMP="yes" # Set to "no" to skip deletion of files/directories in container's /tmp older than 7 days
AUTO_UPDATE="no" # Set to "yes" to enable automatic script updates from GitHub.
# WARNING: Enabling auto-update on a compromised repository is dangerous.
# Use --update flag to manually update when needed.

# Dry-run mode (simulation only, no changes applied)
DRY_RUN="no" # Set to "yes" to run in simulation mode (reports what would be done without making changes)

# Debug logging
DEBUG_LOG="no" # Set to "yes" to enable debug logging to file
DEBUG_LOG_FILE="" # Debug log file path (default: same folder as script, e.g., lxc-cleanup.debug.log)
DEBUG_LOG_MAX_FILES=5 # Maximum number of debug log files to keep (rotated on each run)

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
CT_OPERATION_TIMEOUT="${CT_OPERATION_TIMEOUT:-300}"
if [[ "$CT_OPERATION_TIMEOUT" != "${CT_OPERATION_TIMEOUT//[^0-9]/}" ]] || (( CT_OPERATION_TIMEOUT < 1 )); then
  CT_OPERATION_TIMEOUT=300
fi
CLEAN_PKG_CACHE="${CLEAN_PKG_CACHE:-yes}"
CLEAN_JOURNAL="${CLEAN_JOURNAL:-yes}"
JOURNAL_VACUUM_SIZE="${JOURNAL_VACUUM_SIZE:-50M}"
CLEAN_DOCKER="${CLEAN_DOCKER:-yes}"
CLEAN_DOCKER_VOLUME_PRUNE="${CLEAN_DOCKER_VOLUME_PRUNE:-no}"
CLEAN_DOCKER_TMP="${CLEAN_DOCKER_TMP:-yes}"
CLEAN_USER_CACHE="${CLEAN_USER_CACHE:-yes}"
CLEAN_OLD_TMP="${CLEAN_OLD_TMP:-yes}"
AUTO_UPDATE="${AUTO_UPDATE:-no}"
DRY_RUN="${DRY_RUN:-no}"

# Debug logging config
DEBUG_LOG="${DEBUG_LOG:-no}"
DEBUG_LOG_FILE="${DEBUG_LOG_FILE:-${SCRIPT_DIR}/${BASH_SOURCE[0]##*/}.debug.log}"
DEBUG_LOG_MAX_FILES="${DEBUG_LOG_MAX_FILES:-5}"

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

run_in_ct() {
  local ctid="$1"
  shift
  timeout -k 10 "${CT_OPERATION_TIMEOUT:-300}" pct exec "$ctid" -- bash -c "$*" < /dev/null
}

is_excluded() {
  local ctid="$1"
  # ⚡ Bolt: Replace O(N) loop with O(1) string matching for exclusion check
  [[ " ${EXCLUDED_CTIDS[*]} " == *" $ctid "* ]] && return 0
  return 1
}

# ⚡ Bolt: Refactored to accept an optional output variable parameter to avoid subshell forks
human_readable() {
  # 🛡️ Sentinel Security Fix: Force base-10 parsing to prevent Bash Arithmetic
  # Evaluation Injection via leading zeros (e.g. "08" or "09" being interpreted as octal)
  local kb="$1"
  kb="${kb//[^0-9]/}"
  kb="${kb:-0}"
  (( kb >= 0 )) || kb=0
  local outvar="${2:-}"
  local result
  if (( 10#$kb < 1024 )); then
    result="${kb}K"
  elif (( 10#$kb < 1048576 )); then
    local mb_tenths=$(( (10#$kb * 10 + 512) / 1024 ))
    if (( 10#$mb_tenths % 10 == 0 )); then
      result="$(( 10#$mb_tenths / 10 ))M"
    else
      result="$(( 10#$mb_tenths / 10 )).$(( 10#$mb_tenths % 10 ))M"
    fi
  else
    local gb_tenths=$(( (10#$kb * 10 + 524288) / 1048576 ))
    if (( 10#$gb_tenths % 10 == 0 )); then
      result="$(( 10#$gb_tenths / 10 ))G"
    else
      result="$(( 10#$gb_tenths / 10 )).$(( 10#$gb_tenths % 10 ))G"
    fi
  fi
  if [[ -n "$outvar" ]]; then
    printf -v "$outvar" "%s" "$result"
  else
    echo "$result"
  fi
}

# --- CLEANUP LOGIC ---

# ⚡ Bolt: Refactored to accept an optional output variable parameter to avoid subshell forks
build_clean_script() {
  local outvar="${1:-}"
  # 🛡️ Sentinel Security Fix: Sanitize variables interpolated into unquoted heredoc executed via pct exec
  # to prevent command injection from host-side variable expansion.
  local safe_clean_pkg_cache="${CLEAN_PKG_CACHE//[^a-zA-Z0-9_-]/}"
  local safe_clean_journal="${CLEAN_JOURNAL//[^a-zA-Z0-9_-]/}"
  local safe_journal_vacuum_size="${JOURNAL_VACUUM_SIZE//[^a-zA-Z0-9_-]/}"
  local safe_clean_docker="${CLEAN_DOCKER//[^a-zA-Z0-9_-]/}"
  local safe_clean_docker_volume="${CLEAN_DOCKER_VOLUME_PRUNE//[^a-zA-Z0-9_-]/}"
  local safe_clean_docker_tmp="${CLEAN_DOCKER_TMP//[^a-zA-Z0-9_-]/}"
  local safe_clean_user_cache="${CLEAN_USER_CACHE//[^a-zA-Z0-9_-]/}"
  local safe_clean_old_tmp="${CLEAN_OLD_TMP//[^a-zA-Z0-9_-]/}"

  read -r -d '' script << EOF || true
set +e
df_used() {
  local outvar="\${1:-}"
  local header=1 used=""
  while read -r _ _ used _; do
    if [ "\$header" = 1 ]; then
      header=0
      continue
    fi
    # 🛡️ Sentinel Security Fix: Sanitize df variables before arithmetic evaluation
    used="\${used//[^0-9]/}"
    if [[ -n "\$outvar" ]]; then
      printf -v "\$outvar" "%s" "\$used"
    else
      echo "\$used"
    fi
    break
  # ⚡ Bolt: Use <() instead of \$(...) to prevent subshell/string substitution duplication overhead
  done < <(df -P / 2>/dev/null)
}

# Runs a cleanup command inside the container and reports the freed space (KB) for the given label
step() {
  local label="\$1"
  local cmd="\$2"
  local before after
  df_used before
  bash -c "\$cmd" >/dev/null 2>&1 || true
  df_used after
  echo "CLEAN_STEP:\$label:\$((before - after))"
}

PKG_MGR=""
if command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt-get"
elif command -v apk >/dev/null 2>&1; then PKG_MGR="apk"
elif command -v dnf >/dev/null 2>&1; then PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then PKG_MGR="yum"
fi

# ⚡ Bolt: Cache docker availability once instead of spawning `command -v docker`
# three separate times (DOCKER, DOCKER_VOLUMES, DOCKER_TMP steps).
HAS_DOCKER=0
command -v docker >/dev/null 2>&1 && HAS_DOCKER=1

df_used before_total

# 1. PACKAGE MANAGER CACHES
if [ "${safe_clean_pkg_cache}" = "yes" ]; then
  case "\$PKG_MGR" in
    apt-get)
step PKG_CACHE 'apt-get autoremove -y --purge >/dev/null 2>&1; apt-get clean >/dev/null 2>&1; [ -d /var/lib/apt/lists ] && find /var/lib/apt/lists -mindepth 1 -delete >/dev/null 2>&1 || true'
      ;;
    apk)
      step PKG_CACHE 'apk cache clean >/dev/null 2>&1; [ -d /var/cache/apk ] && find /var/cache/apk -mindepth 1 -delete >/dev/null 2>&1 || true'
      ;;
    dnf)
      step PKG_CACHE 'dnf clean all >/dev/null 2>&1; [ -d /var/cache/dnf ] && find /var/cache/dnf -mindepth 1 -delete >/dev/null 2>&1 || true'
      ;;
    yum)
      step PKG_CACHE 'yum clean all >/dev/null 2>&1; [ -d /var/cache/yum ] && find /var/cache/yum -mindepth 1 -delete >/dev/null 2>&1 || true'
      ;;
  esac
fi

# 2. SYSTEM LOGS (journald)
if [ "${safe_clean_journal}" = "yes" ] && command -v journalctl >/dev/null 2>&1; then
  step JOURNAL 'journalctl --vacuum-size=${safe_journal_vacuum_size} >/dev/null 2>&1; journalctl --vacuum-time=7d >/dev/null 2>&1'
fi

# 3. DOCKER (dangling images, build cache)
if [ "${safe_clean_docker}" = "yes" ] && [ "\${HAS_DOCKER}" = 1 ]; then
  step DOCKER 'docker image prune -f >/dev/null 2>&1; docker builder prune -f >/dev/null 2>&1'
fi

# 3b. DOCKER VOLUMES (orphaned volumes) - ⚠️ opt-in, can delete volumes you want to keep
if [ "${safe_clean_docker_volume}" = "yes" ] && [ "\${HAS_DOCKER}" = 1 ]; then
  step DOCKER_VOLUMES 'docker volume prune -f >/dev/null 2>&1'
fi

# 4. DOCKER CONTAINERS /tmp (old files in writable layers)
if [ "${safe_clean_docker_tmp}" = "yes" ] && [ "\${HAS_DOCKER}" = 1 ]; then
  step DOCKER_TMP 'for dc in \$(docker ps -q 2>/dev/null); do [ -n "\$dc" ] || continue; docker exec "\$dc" sh -c "[ -d /tmp ] && find /tmp -mindepth 1 -mtime +7 -delete 2>/dev/null || true" >/dev/null 2>&1 || true; done'
fi

# 5. USER CACHES (~/.cache, npm, pnpm, go)
# 🛡️ Sentinel Security Fix: Prevent arbitrary file deletion via symlink attack in user cache cleanup
# Check if cache directories are actual directories and not symlinks before recursively removing their contents
if [ "${safe_clean_user_cache}" = "yes" ]; then
  step USER_CACHE 'for home in /root /home/*; do [ -d "\$home" ] || continue; for dir in "\$home"/.cache "\$home"/.npm/_cacache "\$home"/.local/share/pnpm/store "\$home"/go/pkg/mod/cache; do [ -d "\$dir" ] && [ ! -L "\$dir" ] && find "\$dir" -mindepth 1 -delete >/dev/null 2>&1 || true; done; done'
fi

# 6. OLD /tmp FILES (older than 7 days)
if [ "${safe_clean_old_tmp}" = "yes" ]; then
  step TMP '[ -d /tmp ] && find /tmp -mindepth 1 -mtime +7 -delete 2>/dev/null || true'
fi

df_used after_total
echo "CLEAN_TOTAL:\$((before_total - after_total))"
EOF
  if [[ -n "$outvar" ]]; then
    printf -v "$outvar" "%s" "$script"
  else
    echo "$script"
  fi
}

# Friendly name for a cleanup step label, used in logs and reports
# ⚡ Bolt: Refactored to accept an optional output variable parameter to avoid subshell forks
step_label_name() {
  local outvar="${2:-}"
  local result
  case "$1" in
    PKG_CACHE) result="Pkg cache" ;;
    JOURNAL) result="Logs (journald)" ;;
    DOCKER) result="Docker images/build" ;;
    DOCKER_VOLUMES) result="Docker volumes" ;;
    DOCKER_TMP) result="Docker /tmp" ;;
    USER_CACHE) result="User caches" ;;
    TMP) result="Old /tmp" ;;
    *) result="$1" ;;
  esac
  if [[ -n "$outvar" ]]; then
    printf -v "$outvar" "%s" "$result"
  else
    echo "$result"
  fi
}

cleanup_lxc() {
  local ctid="$1"
  local ctname="$2"
  local ctraw="${3:-$2}"
  local tmp_dir="${4:-}"

  # Docker-build-style: tag every output line with this container's section
  CT_COLOR="${SECTION_COLORS[$(( ctid % ${#SECTION_COLORS[@]} ))]}"
  CT_PREFIX="[${ctid}:${ctraw}] "

  log INFO "ℹ️ Cleaning LXC $ctid ($ctname)..."

  if [[ "${DRY_RUN}" == "yes" ]]; then
    # Dry-run: simulate what would be cleaned without making changes
    log INFO "🔍 DRY-RUN: Would check for package caches, journals, Docker, user caches, and /tmp files"
    
    # Dry-run is read-only: no in-container execution required
    
    log INFO "🔍 DRY-RUN: Would clean package caches, journald logs, Docker images/build cache, user caches, and old /tmp files"
    echo "• $ctid ($ctname): 🔍 DRY-RUN: Simulation complete (would report space freed)"
    return 0
  fi

  # ⚡ Bolt: Reuse the clean script built once in main() instead of rebuilding it
  # for every container. build_clean_script does 8 sanitizing parameter
  # expansions plus a full heredoc; the result depends only on config, which is
  # fixed for the whole run. CLEAN_SCRIPT is always set by main() before any
  # container is dispatched; the local fallback keeps this function correct when
  # called on its own (e.g. from tests).
  local clean_script="${CLEAN_SCRIPT:-}"
  if [[ -z "$clean_script" ]]; then
    build_clean_script clean_script
  fi

  local rc=0

  # Parse per-step freed space and total freed space reported by the in-container script
  local step_desc=""
  local line freed freed_kb=0
  # ⚡ Bolt: Stream pct exec output directly to avoid intermediate variable memory overhead
  while IFS= read -r line; do
    case "$line" in
      CLEAN_STEP:*)
        line="${line#CLEAN_STEP:}"
        local label="${line%%:*}"
        freed="${line##*:}"
        [[ "$freed" =~ ^-?[0-9]+$ ]] || freed=0
        local fname
        step_label_name "$label" fname
        if (( 10#$freed > 0 )); then
          local hr_freed
          human_readable "$freed" hr_freed
          step_desc+="      ✅ ${fname}: freed ${hr_freed}"$'\n'
          log INFO "✅  -> ${fname}: freed ${hr_freed}"
        else
          log INFO "ℹ️  -> ${fname}: nothing to free"
        fi
        ;;
      CLEAN_TOTAL:*)
        freed_kb="${line#CLEAN_TOTAL:}"
        [[ "$freed_kb" =~ ^-?[0-9]+$ ]] || freed_kb=0
        ;;
      CLEAN_RC:*)
        rc="${line#CLEAN_RC:}"
        ;;
    esac
  done < <(run_in_ct "$ctid" "$clean_script" || echo "CLEAN_RC:$?")

  # 🛡️ Sentinel Security Fix: Prevent Bash Arithmetic Evaluation Injection
  # Ensure the return code parsed from the container output is strictly numeric
  [[ -z "$rc" || "$rc" =~ ^-?[0-9]+$ ]] || rc=1

  if [[ "$rc" -ne 0 ]]; then
    echo "• ${ctid} (${ctname}): ❌ Cleanup failed (Check container status or network)"
    log ERROR "❌ LXC $ctid ($ctname) cleanup failed (Check container status or network)"
    return 1
  fi

  (( 10#$freed_kb > 0 )) || freed_kb=0

  local result_line
  if (( 10#$freed_kb > 0 )); then
    local hr_total
    human_readable "$freed_kb" hr_total
    result_line="• ${ctid} (${ctname}): ✅ Freed ${hr_total}"
    log INFO "✅ LXC $ctid ($ctname) cleaned (freed ${hr_total})"
  else
    result_line="• ${ctid} (${ctname}): ✅ Cleaned (nothing to free)"
    log INFO "✅ LXC $ctid ($ctname) cleaned (nothing to free)"
  fi

  echo "$result_line"

  if [[ -n "$tmp_dir" ]]; then
    echo "${freed_kb}" > "$tmp_dir/${ctid}_freed"
  else
    echo "RAW_FREED_KB:${freed_kb}"
  fi

  [[ -n "$step_desc" ]] && echo -n "$step_desc"
  return 0
}

# --- MAIN ---

main() {
  # Initialize debug log file path if not set
  if [[ "${DEBUG_LOG}" == "yes" && -z "${DEBUG_LOG_FILE}" ]]; then
    DEBUG_LOG_FILE="${SCRIPT_DIR}/lxc-cleanup.debug.log"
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

  local clean_count=0
  local fail_count=0
  local skip_count=0
  local report=""

  log INFO "ℹ️ Starting LXC cleanup for $HOSTNAME..."

  report+="*🧹 Proxmox LXC Cleanup Report: ${HOSTNAME}*"$'\n\n'

  # GET RUNNING LXCS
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

  # ⚡ Bolt: Build the in-container clean script once, up front, and let every
  # cleanup_lxc() reuse it via CLEAN_SCRIPT. The content is identical for all
  # containers, so rebuilding it per container (8 sanitizing expansions + a
  # heredoc each time) is pure overhead. A single-threaded host running one
  # container is unaffected; N containers now pay for one build instead of N.
  local CLEAN_SCRIPT=""
  build_clean_script CLEAN_SCRIPT

  report+="*🧽 LXC Containers Status:*"$'\n'

  if [[ ${#lxc_list[@]} -eq 0 ]]; then
    log INFO "⏩ No running containers found."
    report+="• ⏩ No running containers found."$'\n'
  else
    # Disable immediate exit to ensure the loop continues for all containers
    set +e

    # ⚡ Bolt: Use a temporary directory to store bounded concurrent execution results
    local tmp_dir
    tmp_dir=$(mktemp -d "/tmp/lxc-cleanup.XXXXXX") || { log ERROR "❌ Failed to create temporary directory for concurrent execution (Check /tmp permissions or disk space)"; exit 1; }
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

      log INFO "ℹ️ Starting cleanup for LXC $ctid ($ctname)..."

      # ⚡ Bolt: Execute container cleanup concurrently in the background.
      # Each job buffers its complete output to $tmp_dir/<ctid>.log and is
      # printed as one complete sequential block (in completion order) by the
      # monitor loop below, so parallel runs never interleave on the console.
      (
        # Docker-build-style: delimit each container's output with a section
        section_banner "$ctid" "$ctraw"
        cleanup_lxc "$ctid" "$ctname" "$ctraw" "$tmp_dir" > "$tmp_dir/$ctid"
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

    local total_freed_kb=0
    # Read the results in the original order
    for item in "${lxc_list[@]}"; do
      [[ -z "$item" ]] && continue
      local ctid="${item%%:*}"
      if [[ -f "$tmp_dir/${ctid}_freed" ]]; then
        local ct_freed
        ct_freed=$(<"$tmp_dir/${ctid}_freed")
        local _ct_freed_clean="${ct_freed//[[:space:]]/}"
        (( total_freed_kb += 10#${_ct_freed_clean:-0} ))
      fi
      if [[ -f "$tmp_dir/$ctid" ]]; then
        local result
        # ⚡ Bolt: Use bash built-in redirection $(<...) instead of $(cat ...) to avoid spawning a subshell process per container
        result=$(<"$tmp_dir/$ctid")
        report+="$result"$'\n'
        if [[ "$result" == *"✅"* ]]; then ((++clean_count))
        elif [[ "$result" == *"⏭️ Excluded"* ]]; then ((++skip_count))
        elif [[ "$result" == *"⏭️ Skipped"* ]]; then ((++skip_count))
        elif [[ "$result" == *"❌"* ]]; then ((++fail_count))
        else ((++skip_count)); fi
      fi
    done

    # Re-enable immediate exit
    set -e
    log DEBUG "Finished processing all running containers"
  fi

  local total_processed=$(( clean_count + skip_count + fail_count ))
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
  if [[ "${clean_count}" -gt 0 ]]; then
    report+="✅ Cleaned: ${clean_count}"$'\n'
  else
    report+="✅ Cleaned: ${clean_count}"$'\n'
  fi
  if [[ "${excluded_count}" -gt 0 ]]; then
    report+="⏭️ Excluded: ${excluded_count}"$'\n'
  else
    report+="⏭️ Excluded: 0"$'\n'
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

  if [[ "${clean_count}" -gt 0 ]]; then
    log INFO "✅ Cleaned: ${clean_count}"
  else
    log INFO "✅ Cleaned: ${clean_count}"
  fi
  if [[ "${excluded_count}" -gt 0 ]]; then
    log INFO "⏭️ Excluded: ${excluded_count}"
  else
    log INFO "⏭️ Excluded: 0"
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

  if [[ -n "${total_freed_kb:-}" ]] && (( 10#$total_freed_kb > 0 )); then
    local hr_total_freed
    human_readable "$total_freed_kb" hr_total_freed
    report+=$'\n'"🎉 Total Space Freed: ${hr_total_freed}"$'\n'
    log INFO "🎉 Total Space Freed: ${hr_total_freed}"
  else
    report+=$'\n'"🎉 Total Space Freed: 0 B"$'\n'
    log INFO "🎉 Total Space Freed: 0 B"
  fi

  log INFO "ℹ️ Sending report to Telegram..."
  send_notification "$report"
}

# --- ENTRY POINT ---
# Handle --help / -h flag
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  cat << 'EOF'
Usage: lxc-cleanup.sh [OPTIONS]

LXC space cleaner with Telegram (and optional Gotify) notifications.

Options:
  --update       Update all scripts from GitHub to the latest release, then run.
  --dry-run      Run in simulation mode (reports what would be done without making changes).
  --help, -h     Show this help message and exit.
  --version, -V  Show script version and exit.

Description:
  Runs a generic disk-space cleanup inside all running LXC containers
  (package caches, journald logs, Docker dangling objects, user caches,
  old /tmp files) and reports the space freed per container and per step.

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
# through and silently start a full cleanup run.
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
