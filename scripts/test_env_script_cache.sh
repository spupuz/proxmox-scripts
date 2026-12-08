#!/usr/bin/env bash
# Regression test (Bolt): lxc-updater.sh must build the in-container env
# script ONCE per run and reuse it for every container, instead of rebuilding it
# inside update_lxc() for each container. build_env_script performs 8
# sanitizing parameter expansions plus a full heredoc; the result depends only on
# config, which is fixed for the whole run, so rebuilding per container is pure
# overhead. This test extracts the real function from the shipped script and
# proves (a) main() seeds ENV_SCRIPT once and (b) the reuse path yields the
# identical script without a second build.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname "$here")"
src="$repo/lxc-updater.sh"
fail=0

if [[ ! -f "$src" ]]; then
  echo "❌ lxc-updater.sh not found"
  exit 1
fi

# Static: main() must seed ENV_SCRIPT via build_env_script before dispatch.
if ! grep -q 'build_env_script ENV_SCRIPT' "$src"; then
  echo "❌ main() does not build ENV_SCRIPT once up front"
  fail=1
else
  echo "✅ main() builds ENV_SCRIPT once"
fi

# Static: update_lxc() must prefer the cached ENV_SCRIPT.
if ! grep -q 'local env_script="${ENV_SCRIPT:-}"' "$src"; then
  echo "❌ update_lxc() does not read the cached ENV_SCRIPT"
  fail=1
else
  echo "✅ update_lxc() reuses cached ENV_SCRIPT"
fi

# Functional: extract the real build_env_script and exercise the reuse path.
start=$(grep -n '^build_env_script() {' "$src" | cut -d: -f1)
# The function body contains nested `}` lines, so find the
# terminator `^}$` that appears after the heredoc's closing `EOF` line.
end=$(awk -v s="$start" 'NR>s && /^EOF$/{e=NR} e && NR>e && /^}$/{print NR; exit}' "$src")
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
sed -n "${start},${end}p" "$src" > "$tmp"
if ! bash -n "$tmp"; then
  echo "❌ extracted build_env_script is not valid bash"
  fail=1
else
  # shellcheck disable=SC1090
  source "$tmp"
  CLEAN_TMP_7_DAYS=yes
  ENV_SCRIPT=""; build_env_script ENV_SCRIPT
  # Reuse path, exactly as update_lxc() now does it.
  use() { local env_script="${ENV_SCRIPT:-}"; if [[ -z "$env_script" ]]; then build_env_script env_script; fi; printf '%s' "$env_script"; }
  a="$(use)"; b="$(use)"
  if [[ "$a" != "$b" ]]; then
    echo "❌ reuse path produced different scripts across calls"
    fail=1
  elif [[ "$a" != "$ENV_SCRIPT" ]]; then
    echo "❌ reuse path did not return the cached script"
    fail=1
  elif ! bash -n <<< "$ENV_SCRIPT"; then
    echo "❌ generated env script is not valid bash"
    fail=1
  else
    echo "✅ reuse path returns the cached, valid script (len=${#ENV_SCRIPT})"
  fi
fi

if (( fail == 0 )); then
  echo "✅ Env-script cache tests passed."
fi
exit "$fail"