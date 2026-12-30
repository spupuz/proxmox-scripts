#!/bin/bash
# Test that send_gotify() in all main scripts validates the GOTIFY_SERVER
# scheme before building the curl request. A GOTIFY_SERVER like file:/// or
# ftp:// must be rejected because --proto '=https' is only applied to https://
# values, so a non-HTTP scheme could leak the X-Gotify-Key token or read
# local files into $RESPONSE.

fail=0

for script in lxc-updater.sh lxc-cleanup.sh system-update-notifier.sh pve-update-notifier.sh; do
    # The scheme validation regex must be present before the URL is built
    if ! grep -q 'if \[\[ ! "$GOTIFY_SERVER" =~ \^https?:// \]\]' "$script"; then
        echo "❌ Error: $script send_gotify() is missing the GOTIFY_SERVER scheme validation"
        fail=1
    fi
    # The validation must appear before the /message URL construction
    if ! grep -B4 'local url="${GOTIFY_SERVER}/message"' "$script" | grep -q 'GOTIFY_SERVER must start with'; then
        echo "❌ Error: $script scheme validation is not adjacent to the URL construction"
        fail=1
    fi
done

if [[ $fail -eq 0 ]]; then
    echo "✅ Gotify scheme validation tests passed."
fi
exit $fail
