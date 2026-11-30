#!/usr/bin/env bash
# Regression test (Bolt): lxc-cleanup.sh must build the in-container clean
# script ONCE per run and reuse it for every container, instead of rebuilding it
# inside cleanup_lxc() for each container. build_clean_script performs 8
# sanitizing parameter expansions plus a full heredoc; the result depends only on
# config, which is fixed for the whole run, so rebuilding per container is pure
# overhead. This test extracts the real function from the shipped script and
# proves (a) main() seeds CLEAN_SCRIPT once and (b) the reuse path yields the
# identical script without a second build.
#
# Second Bolt regression covered here: the generated in-container script must
# measure disk usage ONCE per cleanup step. The "before" reading of a step is
# the same filesystem state as the "after" reading of the previous step, so it
# is reused from the cached value instead of spawning another df process.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(dirname "$here")"
src="$repo/lxc-cleanup.sh"
fail=0

if [[ ! -f "$src" ]]; then
  echo "❌ lxc-cleanup.sh not found"
  exit 1
fi

# Static: main() must seed CLEAN_SCRIPT via build_clean_script before dispatch.
if ! grep -q 'build_clean_script CLEAN_SCRIPT' "$src"; then
  echo "❌ main() does not build CLEAN_SCRIPT once up front"
  fail=1
else
  echo "✅ main() builds CLEAN_SCRIPT once"
fi

# Static: cleanup_lxc() must prefer the cached CLEAN_SCRIPT.
if ! grep -q 'local clean_script="${CLEAN_SCRIPT:-}"' "$src"; then
  echo "❌ cleanup_lxc() does not read the cached CLEAN_SCRIPT"
  fail=1
else
  echo "✅ cleanup_lxc() reuses cached CLEAN_SCRIPT"
fi

# Functional: extract the real build_clean_script and exercise the reuse path.
start=$(grep -n '^build_clean_script() {' "$src" | cut -d: -f1)
# The function body contains nested `}` lines (df_used, step), so find the
# terminator `^}$` that appears after the heredoc's closing `EOF` line.
end=$(awk -v s="$start" 'NR>s && /^EOF$/{e=NR} e && NR>e && /^}$/{print NR; exit}' "$src")
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
sed -n "${start},${end}p" "$src" > "$tmp"
if ! bash -n "$tmp"; then
  echo "❌ extracted build_clean_script is not valid bash"
  fail=1
else
  # shellcheck disable=SC1090
  source "$tmp"
  CLEAN_PKG_CACHE=yes; CLEAN_JOURNAL=no; JOURNAL_VACUUM_SIZE=50M
  CLEAN_DOCKER=no; CLEAN_DOCKER_VOLUME_PRUNE=no; CLEAN_DOCKER_TMP=no
  CLEAN_USER_CACHE=no; CLEAN_OLD_TMP=no
  CLEAN_SCRIPT=""; build_clean_script CLEAN_SCRIPT
  # Reuse path, exactly as cleanup_lxc() now does it.
  use() { local clean_script="${CLEAN_SCRIPT:-}"; if [[ -z "$clean_script" ]]; then build_clean_script clean_script; fi; printf '%s' "$clean_script"; }
  a="$(use)"; b="$(use)"
  if [[ "$a" != "$b" ]]; then
    echo "❌ reuse path produced different scripts across calls"
    fail=1
  elif [[ "$a" != "$CLEAN_SCRIPT" ]]; then
    echo "❌ reuse path did not return the cached script"
    fail=1
  elif ! bash -n <<< "$CLEAN_SCRIPT"; then
    echo "❌ generated clean script is not valid bash"
    fail=1
  else
    echo "✅ reuse path returns the cached, valid script (len=${#CLEAN_SCRIPT})"
  fi
fi

# --- Bolt: one df invocation per cleanup step --------------------------------
# The generated in-container script measures the used space before and after
# every cleanup step. The "before" reading is the same filesystem state as the
# previous step's "after" reading, so it is taken from the cached value now.
# This runs the real generated df_used()/step() against a fake df that counts
# invocations: two steps plus the two total readings must cost 4 df processes
# (was 6) while the reported freed space stays exactly the same.
if [[ -z "${CLEAN_SCRIPT:-}" ]]; then
  echo "❌ CLEAN_SCRIPT was not generated"
  fail=1
else
  tdir="$(mktemp -d)"
  trap 'rm -f "$tmp"; rm -rf "$tdir"' EXIT
  fns="$tdir/fns.sh"
  awk '/^df_used\(\) \{/{p=1} p{print} p && /^}$/{c++; if(c==2) exit}' <<< "$CLEAN_SCRIPT" > "$fns"
  if ! bash -n "$fns"; then
    echo "❌ extracted df_used/step is not valid bash"
    fail=1
  else
    bindir="$tdir/bin"; mkdir -p "$bindir"
    cat > "$bindir/df" <<'DFSTUB'
#!/usr/bin/env bash
n=$(cat "$DF_COUNT_FILE" 2>/dev/null || echo 0)
printf '%s' "$((n + 1))" > "$DF_COUNT_FILE"
used=$(cat "$DF_USED_FILE" 2>/dev/null || echo 0)
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/sda1 100000 %s 50000 50%% /\n' "$used"
DFSTUB
    chmod +x "$bindir/df"
    count="$tdir/df.count"; usedf="$tdir/df.used"
    : > "$count"; printf '1000' > "$usedf"
    out=$(PATH="$bindir:$PATH" DF_COUNT_FILE="$count" DF_USED_FILE="$usedf" bash -c '
      set +e
      LAST_USED=0
      source "$1"
      df_used before_total
      step L1 "printf 900 > \$DF_USED_FILE"
      step L2 "printf 800 > \$DF_USED_FILE"
      df_used after_total
      echo "CLEAN_TOTAL:$((before_total - after_total))"
    ' _ "$fns" 2>&1)
    calls="$(cat "$count")"
    if [[ "$calls" != "4" ]]; then
      echo "❌ expected 4 df invocations for 2 steps + 2 totals, got '$calls'"
      fail=1
    elif [[ "$out" != *"CLEAN_STEP:L1:100"* || "$out" != *"CLEAN_STEP:L2:100"* || "$out" != *"CLEAN_TOTAL:200"* ]]; then
      echo "❌ freed space reporting changed (out=$out)"
      fail=1
    else
      echo "✅ df reuse: 4 df invocations instead of 6, freed space unchanged"
    fi
  fi
fi

if (( fail == 0 )); then
  echo "✅ Clean-script cache tests passed."
fi
exit "$fail"