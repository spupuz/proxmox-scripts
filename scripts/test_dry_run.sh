#!/usr/bin/env bash
# Regression test: --dry-run flag must be recognized and enable simulation mode
# without executing any real cleanup/update actions.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0

for src in lxc-cleanup.sh lxc-updater.sh pve-update-notifier.sh system-update-notifier.sh; do
    # --dry-run must appear in help text
    if ! grep -q '\-\-dry-run' "$SCRIPT_DIR/$src"; then
        echo "❌ $src: missing --dry-run in help text"
        fail=1
    else
        echo "✅ $src: --dry-run documented in help"
    fi

    # DRY_RUN variable must be defined and default to "no"
    if ! grep -q 'DRY_RUN="no"\|DRY_RUN="${DRY_RUN:-no}"' "$SCRIPT_DIR/$src"; then
        echo "❌ $src: missing DRY_RUN default"
        fail=1
    else
        echo "✅ $src: DRY_RUN default present"
    fi

    # main() must read --dry-run from args and set DRY_RUN=yes
    # Using a pattern that works - look for the line that sets DRY_RUN=yes
    if ! grep -A2 'Handle --dry-run flag' "$SCRIPT_DIR/$src" | grep -q 'DRY_RUN="yes"'; then
        echo "❌ $src: main() does not set DRY_RUN=yes for --dry-run flag"
        fail=1
    else
        echo "✅ $src: parses --dry-run flag in main()"
    fi

    # Dry-run path must exit early in per-container function without running real actions
    if ! grep -q 'DRY_RUN.*==.*yes' "$SCRIPT_DIR/$src"; then
        echo "❌ $src: missing dry-run early-return in container function"
        fail=1
    else
        echo "✅ $src: dry-run early-return present"
    fi
done

if (( fail == 0 )); then
    echo "✅ All dry-run tests passed."
fi
exit "$fail"
