#!/bin/bash
# Morning Digest Generator — loads all settings from a config file.
# See .morning-digest-config.example

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

resolve_config_path() {
    if [ -n "${MORNING_DIGEST_CONFIG:-}" ]; then
        printf '%s' "$MORNING_DIGEST_CONFIG"
        return
    fi
    local c
    for c in "$HOME/.morning-digest-config" "$SCRIPT_DIR/.morning-digest-config"; do
        if [ -f "$c" ]; then
            printf '%s' "$c"
            return
        fi
    done
}

CONFIG_FILE="$(resolve_config_path)"
if [ -z "$CONFIG_FILE" ] || [ ! -f "$CONFIG_FILE" ]; then
    echo "ERROR: No config file found."
    echo "Create ~/.morning-digest-config (see .morning-digest-config.example) or set MORNING_DIGEST_CONFIG."
    exit 1
fi

set -a
# shellcheck disable=SC1090
. "$CONFIG_FILE"
set +a

: "${OUTPUT_DIR:=$HOME/.local/share/morning-digest}"
: "${OUTPUT_FILENAME:=morning-digest.html}"
: "${GH_PR_LIMIT:=50}"
: "${JIRA_MAX_RESULTS:=20}"
: "${DIGEST_PAGE_TITLE:=Morning Digest}"
: "${JIRA_BLOCKERS_HEADING:=Jira: Blockers}"
: "${JIRA_BLOCKERS_DESCRIPTION:=}"
: "${JIRA_TICKETS_HEADING:=Jira: Your Active Tickets}"
: "${JIRA_TICKETS_DESCRIPTION:=}"

OUTPUT_FILE="$OUTPUT_DIR/$OUTPUT_FILENAME"
JIRA_BROWSE_PREFIX="${JIRA_URL%/}/browse"

html_escape() {
    printf '%s' "${1:-}" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

# Truncate for safe HTML snippets (avoid huge error blobs in the page).
clip_msg() {
    local t="${1:-}"
    local max="${2:-400}"
    t="${t//$'\n'/ }"
    t="${t//$'\r'/ }"
    if [ "${#t}" -gt "$max" ]; then
        printf '%s…' "${t:0:max}"
    else
        printf '%s' "$t"
    fi
}

# First arg: non-empty if this source failed. Second: numeric count for display.
digest_stat_number() {
    if [ -n "$1" ]; then
        printf '%s' '<span class="summary-number summary-failed" title="Failed to load; see errors below">—</span>'
    else
        printf '<span class="summary-number">%s</span>' "$2"
    fi
}

digest_count_badge() {
    if [ -n "$1" ]; then
        printf '%s' '<span class="count count-failed" title="Failed to load; see error below">—</span>'
    else
        printf '<span class="count">%s</span>' "$2"
    fi
}

missing=()
[ -z "${GITHUB_USERNAME:-}" ] && missing+=(GITHUB_USERNAME)
[ -z "${JIRA_EMAIL:-}" ] && missing+=(JIRA_EMAIL)
[ -z "${JIRA_URL:-}" ] && missing+=(JIRA_URL)
[ -z "${JIRA_API_TOKEN:-}" ] && missing+=(JIRA_API_TOKEN)
[ -z "${BLOCKER_JQL:-}" ] && missing+=(BLOCKER_JQL)
[ -z "${YOUR_TICKETS_JQL:-}" ] && missing+=(YOUR_TICKETS_JQL)
if [ "${#missing[@]}" -gt 0 ]; then
    echo "ERROR: Set these in $CONFIG_FILE (or export before running): ${missing[*]}"
    exit 1
fi

mkdir -p "$OUTPUT_DIR"

# Jira Cloud returns 410 for legacy GET /rest/api/2/search — use enhanced search (v3).
# https://developer.atlassian.com/cloud/jira/platform/rest/v3/api-group-issue-search/
jira_jql_search_http_code() {
    local jql="$1"
    local bodyf="$2"
    local errf="$3"
    local payload
    payload=$(jq -n \
        --arg jql "$jql" \
        --argjson max "$JIRA_MAX_RESULTS" \
        '{jql: $jql, maxResults: $max,
          fields: ["key", "summary", "status", "priority", "created", "updated", "components"]}')
    curl -sS -o "$bodyf" -w '%{http_code}' -u "$JIRA_EMAIL:$JIRA_API_TOKEN" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        -X POST \
        "${JIRA_URL%/}/rest/api/3/search/jql" \
        -d "$payload" 2>"$errf"
}

echo "Collecting data for morning digest..."

REVIEW_PRS_ERR=""
AUTHORED_PRS_ERR=""
BLOCKERS_ERR=""
YOUR_TICKETS_ERR=""

# --- GitHub: review requests ---
echo "Fetching GitHub review requests..."
errf=$(mktemp)
set +e
out=$(gh search prs --review-requested="$GITHUB_USERNAME" --state=open --json title,url,repository,author,updatedAt --limit "$GH_PR_LIMIT" 2>"$errf")
gh_rc=$?
set -e
if [ "$gh_rc" -ne 0 ]; then
    REVIEW_PRS='[]'
    REVIEW_PRS_ERR="$(html_escape "$(clip_msg "$(cat "$errf")")")"
elif ! echo "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    REVIEW_PRS='[]'
    REVIEW_PRS_ERR="$(html_escape "$(clip_msg "gh returned non-array JSON: $out")")"
else
    REVIEW_PRS="$out"
fi
rm -f "$errf"

# --- GitHub: authored PRs ---
echo "Fetching authored PRs..."
errf=$(mktemp)
set +e
out=$(gh search prs --author="$GITHUB_USERNAME" --state=open --json title,url,repository,updatedAt,isDraft --limit "$GH_PR_LIMIT" 2>"$errf")
gh_rc=$?
set -e
if [ "$gh_rc" -ne 0 ]; then
    AUTHORED_PRS='[]'
    AUTHORED_PRS_ERR="$(html_escape "$(clip_msg "$(cat "$errf")")")"
elif ! echo "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    AUTHORED_PRS='[]'
    AUTHORED_PRS_ERR="$(html_escape "$(clip_msg "gh returned non-array JSON: $out")")"
else
    AUTHORED_PRS="$out"
fi
rm -f "$errf"

# --- Jira: blockers ---
echo "Fetching Jira blockers..."
bodyf=$(mktemp)
errf=$(mktemp)
set +e
code=$(jira_jql_search_http_code "$BLOCKER_JQL" "$bodyf" "$errf")
curl_rc=$?
set -e
body=$(cat "$bodyf" 2>/dev/null || true)
rm -f "$bodyf"
if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
    BLOCKERS='{"issues":[]}'
    BLOCKERS_ERR="$(html_escape "$(clip_msg "curl failed (exit $curl_rc, HTTP ${code:-?}). $(cat "$errf" 2>/dev/null) $body")")"
elif [ "$code" != "200" ]; then
    BLOCKERS='{"issues":[]}'
    jem=$(echo "$body" | jq -r '([.errorMessages[]?] + (if (.errors | type) == "object" then [.errors | to_entries[] | "\(.key): \(.value)"] else [] end)) | join("; ")' 2>/dev/null || true)
    if [ -n "$jem" ] && [ "$jem" != "null" ]; then
        BLOCKERS_ERR="$(html_escape "$(clip_msg "HTTP $code — $jem")")"
    else
        BLOCKERS_ERR="$(html_escape "$(clip_msg "HTTP $code — $(cat "$errf" 2>/dev/null) $body")")"
    fi
elif ! echo "$body" | jq -e '.issues | type == "array"' >/dev/null 2>&1; then
    BLOCKERS='{"issues":[]}'
    BLOCKERS_ERR="$(html_escape "$(clip_msg "Unexpected Jira JSON (no .issues array): $body")")"
else
    BLOCKERS="$body"
fi
rm -f "$errf"

# --- Jira: your tickets ---
echo "Fetching your active Jira tickets..."
bodyf=$(mktemp)
errf=$(mktemp)
set +e
code=$(jira_jql_search_http_code "$YOUR_TICKETS_JQL" "$bodyf" "$errf")
curl_rc=$?
set -e
body=$(cat "$bodyf" 2>/dev/null || true)
rm -f "$bodyf"
if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
    YOUR_TICKETS='{"issues":[]}'
    YOUR_TICKETS_ERR="$(html_escape "$(clip_msg "curl failed (exit $curl_rc, HTTP ${code:-?}). $(cat "$errf" 2>/dev/null) $body")")"
elif [ "$code" != "200" ]; then
    YOUR_TICKETS='{"issues":[]}'
    jem=$(echo "$body" | jq -r '([.errorMessages[]?] + (if (.errors | type) == "object" then [.errors | to_entries[] | "\(.key): \(.value)"] else [] end)) | join("; ")' 2>/dev/null || true)
    if [ -n "$jem" ] && [ "$jem" != "null" ]; then
        YOUR_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $jem")")"
    else
        YOUR_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $(cat "$errf" 2>/dev/null) $body")")"
    fi
elif ! echo "$body" | jq -e '.issues | type == "array"' >/dev/null 2>&1; then
    YOUR_TICKETS='{"issues":[]}'
    YOUR_TICKETS_ERR="$(html_escape "$(clip_msg "Unexpected Jira JSON (no .issues array): $body")")"
else
    YOUR_TICKETS="$body"
fi
rm -f "$errf"

REVIEW_COUNT=$(echo "$REVIEW_PRS" | jq 'length' 2>/dev/null || echo 0)
AUTHORED_COUNT=$(echo "$AUTHORED_PRS" | jq '[.[] | select(.isDraft == false)] | length' 2>/dev/null || echo 0)
BLOCKER_COUNT=$(echo "$BLOCKERS" | jq '.issues | length' 2>/dev/null || echo 0)
TICKET_COUNT=$(echo "$YOUR_TICKETS" | jq '.issues | length' 2>/dev/null || echo 0)

SN_REV=$(digest_stat_number "$REVIEW_PRS_ERR" "$REVIEW_COUNT")
SN_AUTH=$(digest_stat_number "$AUTHORED_PRS_ERR" "$AUTHORED_COUNT")
SN_BLK=$(digest_stat_number "$BLOCKERS_ERR" "$BLOCKER_COUNT")
SN_TICK=$(digest_stat_number "$YOUR_TICKETS_ERR" "$TICKET_COUNT")
CB_REV=$(digest_count_badge "$REVIEW_PRS_ERR" "$REVIEW_COUNT")
CB_AUTH=$(digest_count_badge "$AUTHORED_PRS_ERR" "$AUTHORED_COUNT")
CB_BLK=$(digest_count_badge "$BLOCKERS_ERR" "$BLOCKER_COUNT")
CB_TICK=$(digest_count_badge "$YOUR_TICKETS_ERR" "$TICKET_COUNT")

DIGEST_DATE="$(date '+%A, %B %d, %Y')"
LAST_UPDATED="$(date '+%Y-%m-%d %H:%M:%S %Z')"
LAST_UPDATED_ISO="$(date '+%Y-%m-%dT%H:%M:%S%:z')"
SCRIPT_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
REFRESH_CMD_LINE="/bin/bash $(printf %q "$SCRIPT_PATH")"
REFRESH_CMD_HTML="$(html_escape "$REFRESH_CMD_LINE")"

# Generate HTML
echo "Generating HTML digest..."

cat > "$OUTPUT_FILE" << EOF
<!DOCTYPE html>
<html>
<head>
<meta charset="UTF-8">
<title>${DIGEST_PAGE_TITLE}</title>
<style>
body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; line-height: 1.6; color: #333; max-width: 900px; margin: 0 auto; padding: 20px; background: #f5f5f5; }
.container { background: white; border-radius: 8px; padding: 30px; box-shadow: 0 2px 4px rgba(0,0,0,0.1); }
h1 { color: #2c3e50; border-bottom: 3px solid #3498db; padding-bottom: 15px; margin-top: 0; }
h2 { color: #34495e; margin-top: 35px; border-left: 4px solid #3498db; padding-left: 15px; background: #f8f9fa; padding: 10px 15px; border-radius: 4px; }
h3 { color: #7f8c8d; margin-top: 25px; font-size: 1.1em; border-bottom: 1px solid #ecf0f1; padding-bottom: 8px; }
.count { background: #3498db; color: white; padding: 2px 10px; border-radius: 12px; font-size: 0.85em; margin-left: 10px; }
.empty { color: #95a5a6; font-style: italic; padding: 15px; background: #ecf0f1; border-radius: 5px; margin: 10px 0; }
.issue { background: #f8f9fa; border-left: 4px solid #e74c3c; padding: 15px; margin: 12px 0; border-radius: 4px; }
.issue.blocker { border-left-color: #e74c3c; background: #fff5f5; }
.issue.critical { border-left-color: #e67e22; }
.issue.major { border-left-color: #f39c12; }
.issue.in-progress { border-left-color: #f39c12; background: #fffbf0; }
.pr { background: #f0f9ff; border-left: 4px solid #2ecc71; padding: 15px; margin: 12px 0; border-radius: 4px; }
.pr-title { font-weight: 600; color: #2c3e50; margin-bottom: 5px; }
.meta { font-size: 0.9em; color: #7f8c8d; margin-top: 5px; }
.label { display: inline-block; padding: 3px 10px; border-radius: 3px; font-size: 0.85em; margin-right: 8px; font-weight: 600; }
.label.blocker { background: #e74c3c; color: white; }
.label.critical { background: #e67e22; color: white; }
.label.major { background: #f39c12; color: white; }
.label.in-progress { background: #f39c12; color: white; }
.label.new { background: #3498db; color: white; }
.label.backlog { background: #95a5a6; color: white; }
a { color: #3498db; text-decoration: none; font-weight: 500; }
a:hover { text-decoration: underline; }
.summary { background: #e8f4f8; padding: 15px; border-radius: 6px; margin: 20px 0; border-left: 4px solid #3498db; }
.summary-stat { display: inline-block; margin-right: 20px; }
.summary-number { font-size: 1.5em; font-weight: bold; color: #3498db; }
.summary-failed { color: #c0392b !important; }
.count-failed { background: #c0392b !important; }
.digest-warnings { background: #fff8e6; border: 1px solid #f0ad4e; padding: 16px 18px; border-radius: 6px; margin: 16px 0; color: #5c4a00; }
.digest-warnings h2 { margin: 0 0 10px 0; font-size: 1.05em; color: #856404; border: none; padding: 0; background: transparent; }
.digest-warnings ul { margin: 8px 0 0 1.2em; padding: 0; }
.digest-warnings code { background: #fff; padding: 1px 6px; border-radius: 3px; font-size: 0.9em; }
.fetch-error { background: #fdecea; border-left: 4px solid #c0392b; padding: 12px 14px; margin: 12px 0; border-radius: 4px; color: #5c1f1a; font-size: 0.95em; }
.fetch-error strong { display: block; margin-bottom: 6px; color: #922b21; }
.digest-date { color: #7f8c8d; font-size: 1.1em; margin: 0 0 0.2em 0; }
.last-updated { color: #95a5a6; font-size: 0.95em; margin: 0 0 1em 0; }
.last-updated time { font-variant-numeric: tabular-nums; }
.refresh-hint { background: #f0f7fb; border-left: 4px solid #3498db; padding: 12px 14px; margin: 0 0 1.25em 0; border-radius: 4px; font-size: 0.95em; color: #34495e; }
.refresh-hint p { margin: 0.4em 0 0.6em 0; }
.refresh-hint code { display: block; margin-top: 6px; padding: 10px 12px; background: #fff; border: 1px solid #d5e6f0; border-radius: 4px; font-size: 0.88em; overflow-x: auto; white-space: pre-wrap; word-break: break-all; }
</style>
</head>
<body>
<div class="container">
<h1>🌅 ${DIGEST_PAGE_TITLE}</h1>
EOF

# Date heading + when this file was generated (cron refresh time) + how to regenerate
{
    printf '<p class="digest-date"><strong>%s</strong></p>\n' "$(html_escape "$DIGEST_DATE")"
    printf '<p class="last-updated">Last updated: <time datetime="%s">%s</time></p>\n' \
        "$(html_escape "$LAST_UPDATED_ISO")" "$(html_escape "$LAST_UPDATED")"
    printf '<div class="refresh-hint"><strong>Refresh this digest</strong><p>Reloading the page does not fetch new GitHub or Jira data. In a terminal, run:</p><code>%s</code></div>\n' \
        "$REFRESH_CMD_HTML"
} >> "$OUTPUT_FILE"

if [ -n "$REVIEW_PRS_ERR$AUTHORED_PRS_ERR$BLOCKERS_ERR$YOUR_TICKETS_ERR" ]; then
    cat >> "$OUTPUT_FILE" << 'WARN_TOP'
<div class="digest-warnings">
<h2>⚠ Some data sources failed</h2>
<p>The rest of the digest still ran. Fix auth, JQL, or network, then re-run the script. Hints: <code>gh auth status</code>, Atlassian API token, <code>JIRA_URL</code>, and cron <code>PATH</code> for <code>gh</code> / <code>curl</code> / <code>jq</code>.</p>
<ul>
WARN_TOP
    [ -n "$REVIEW_PRS_ERR" ] && printf '  <li><strong>GitHub — review requests:</strong> %s</li>\n' "$REVIEW_PRS_ERR" >> "$OUTPUT_FILE"
    [ -n "$AUTHORED_PRS_ERR" ] && printf '  <li><strong>GitHub — authored PRs:</strong> %s</li>\n' "$AUTHORED_PRS_ERR" >> "$OUTPUT_FILE"
    [ -n "$BLOCKERS_ERR" ] && printf '  <li><strong>Jira — blockers query:</strong> %s</li>\n' "$BLOCKERS_ERR" >> "$OUTPUT_FILE"
    [ -n "$YOUR_TICKETS_ERR" ] && printf '  <li><strong>Jira — your tickets query:</strong> %s</li>\n' "$YOUR_TICKETS_ERR" >> "$OUTPUT_FILE"
    echo '</ul></div>' >> "$OUTPUT_FILE"
fi

# Summary stats
cat >> "$OUTPUT_FILE" << EOF
<div class="summary">
<div class="summary-stat">
${SN_REV} review requests
</div>
<div class="summary-stat">
${SN_AUTH} authored PRs
</div>
<div class="summary-stat">
${SN_BLK} blockers
</div>
<div class="summary-stat">
${SN_TICK} active tickets
</div>
</div>

<h2>🔍 GitHub Pull Requests</h2>

<h3>PRs Where You're Requested as Reviewer ${CB_REV}</h3>
EOF

# Add review request PRs
if [ -n "$REVIEW_PRS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load review requests</strong><br/>%s</div>\n' "$REVIEW_PRS_ERR" >> "$OUTPUT_FILE"
elif [ "$REVIEW_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No pending review requests</div>' >> "$OUTPUT_FILE"
else
    echo "$REVIEW_PRS" | jq -r '.[] |
        "<div class=\"pr\">\n<div class=\"pr-title\"><a href=\"" + .url + "\">" + .title + "</a></div>\n<div class=\"meta\">" + .repository.name + " • Author: " + .author.login + " • Updated: " + (.updatedAt | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add authored PRs
cat >> "$OUTPUT_FILE" << EOF

<h3>PRs You Authored (Open, Non-Draft) ${CB_AUTH}</h3>
EOF

if [ -n "$AUTHORED_PRS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load authored PRs</strong><br/>%s</div>\n' "$AUTHORED_PRS_ERR" >> "$OUTPUT_FILE"
elif [ "$AUTHORED_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No open PRs authored by you</div>' >> "$OUTPUT_FILE"
else
    echo "$AUTHORED_PRS" | jq -r '.[] | select(.isDraft == false) |
        "<div class=\"pr\">\n<div class=\"pr-title\"><a href=\"" + .url + "\">" + .title + "</a></div>\n<div class=\"meta\">" + .repository.name + " • Updated: " + (.updatedAt | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add Jira blockers
cat >> "$OUTPUT_FILE" << EOF

<h2>🚨 ${JIRA_BLOCKERS_HEADING} ${CB_BLK}</h2>
EOF
if [ -n "$JIRA_BLOCKERS_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_BLOCKERS_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ -n "$BLOCKERS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load blockers (Jira)</strong><br/>%s</div>\n' "$BLOCKERS_ERR" >> "$OUTPUT_FILE"
elif [ "$BLOCKER_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No matching blocker issues</div>' >> "$OUTPUT_FILE"
else
    echo "$BLOCKERS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" '.issues[] |
        "<div class=\"issue blocker\">\n<div><span class=\"label blocker\">" + (.fields.priority.name // "UNDEFINED") + "</span> <span class=\"label new\">" + (.fields.status.name | ascii_upcase) + "</span></div>\n<div class=\"pr-title\"><a href=\"" + $browse + "/" + .key + "\">" + .key + "</a> - " + .fields.summary + "</div>\n<div class=\"meta\">Created: " + (.fields.created | split("T")[0]) + " • Updated: " + (.fields.updated | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add your active tickets
cat >> "$OUTPUT_FILE" << EOF

<h2>📋 ${JIRA_TICKETS_HEADING} ${CB_TICK}</h2>
EOF
if [ -n "$JIRA_TICKETS_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_TICKETS_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ -n "$YOUR_TICKETS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load your tickets (Jira)</strong><br/>%s</div>\n' "$YOUR_TICKETS_ERR" >> "$OUTPUT_FILE"
elif [ "$TICKET_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No active tickets</div>' >> "$OUTPUT_FILE"
else
    echo "$YOUR_TICKETS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" '.issues[] |
        "<div class=\"issue " + (if .fields.status.name == "In Progress" then "in-progress" else "" end) + "\">\n<div><span class=\"label " + (.fields.priority.name | ascii_downcase) + "\">" + (.fields.priority.name // "UNDEFINED") + "</span> <span class=\"label " + (.fields.status.name | ascii_downcase) + "\">" + (.fields.status.name | ascii_upcase) + "</span></div>\n<div class=\"pr-title\"><a href=\"" + $browse + "/" + .key + "\">" + .key + "</a> - " + .fields.summary + "</div>\n<div class=\"meta\">Created: " + (.fields.created | split("T")[0]) + " • Updated: " + (.fields.updated | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Footer
cat >> "$OUTPUT_FILE" << 'EOF'

<hr style="margin-top: 40px; border: none; border-top: 1px solid #ecf0f1;">
<p style="font-size: 0.85em; color: #95a5a6; text-align: center;">
Generated by Morning Digest • Local Cron Job
</p>
</div>
</body>
</html>
EOF

echo "✓ Digest generated: $OUTPUT_FILE"
echo "✓ Open in browser: file://$OUTPUT_FILE"
if [ -n "$REVIEW_PRS_ERR$AUTHORED_PRS_ERR$BLOCKERS_ERR$YOUR_TICKETS_ERR" ]; then
    echo "WARNING: One or more sources failed — see the yellow banner and red boxes in the HTML." >&2
fi

# Open in browser automatically (optional - comment out if you don't want this)
# Uncomment ONE of these based on your OS:
# macOS:
# open "$OUTPUT_FILE"
# Linux:
# xdg-open "$OUTPUT_FILE" &
# WSL:
# explorer.exe "$OUTPUT_FILE"
