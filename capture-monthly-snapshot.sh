#!/bin/bash
# Captures RTK monthly token stats as a JSON snapshot on the last day of each month.
# Scheduled via cron on days 28-31; exits early if today is not actually the last day.

set -e

SNAPSHOT_DIR="${HOME}/.local/share/morning-digest"
SNAPSHOT_FILE="${SNAPSHOT_DIR}/monthly-snapshots.json"
MONTH=$(date '+%Y-%m')

# Guard: only run on the actual last day of the month
if [ "$(date -d tomorrow '+%d')" != "01" ]; then
    exit 0
fi

mkdir -p "$SNAPSHOT_DIR"

echo "Capturing monthly snapshot for $MONTH..."

rtk_json=$(rtk gain --format json --monthly 2>/dev/null) || {
    echo "ERROR: rtk gain --format json --monthly failed" >&2
    exit 1
}

month_data=$(echo "$rtk_json" | jq -c --arg m "$MONTH" '.monthly[] | select(.month == $m)' 2>/dev/null)
if [ -z "$month_data" ] || [ "$month_data" = "null" ]; then
    echo "ERROR: no RTK data found for $MONTH" >&2
    exit 1
fi

snapshot=$(echo "$month_data" | jq -c --arg ts "$(date -Iseconds)" '. + {captured_at: $ts}')

if [ -f "$SNAPSHOT_FILE" ]; then
    updated=$(jq --argjson s "$snapshot" \
        '[.[] | select(.month != $s.month)] + [$s] | sort_by(.month)' \
        "$SNAPSHOT_FILE")
else
    updated="[$snapshot]"
fi

printf '%s\n' "$updated" > "$SNAPSHOT_FILE"
echo "✓ Snapshot saved for $MONTH to $SNAPSHOT_FILE"
