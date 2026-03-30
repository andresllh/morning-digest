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

# Temporary file for data collection
TEMP_DATA="/tmp/digest-data-$$.json"

echo "Collecting data for morning digest..."

# Collect GitHub PR review requests
echo "Fetching GitHub review requests..."
REVIEW_PRS=$(gh search prs --review-requested="$GITHUB_USERNAME" --state=open --json title,url,repository,author,updatedAt --limit "$GH_PR_LIMIT" 2>/dev/null || echo "[]")

# Collect authored PRs (excluding drafts)
echo "Fetching authored PRs..."
AUTHORED_PRS=$(gh search prs --author="$GITHUB_USERNAME" --state=open --json title,url,repository,updatedAt,isDraft --limit "$GH_PR_LIMIT" 2>/dev/null || echo "[]")

# Query Jira for blockers
echo "Fetching Jira blockers..."
BLOCKERS=$(curl -s -u "$JIRA_EMAIL:$JIRA_API_TOKEN" \
  -X GET \
  -H "Content-Type: application/json" \
  "$JIRA_URL/rest/api/2/search?jql=$(echo "$BLOCKER_JQL" | jq -sRr @uri)&fields=key,summary,status,priority,created,updated,components&maxResults=$JIRA_MAX_RESULTS" 2>/dev/null || echo '{"issues":[]}')

# Query Jira for your active tickets
echo "Fetching your active Jira tickets..."
YOUR_TICKETS=$(curl -s -u "$JIRA_EMAIL:$JIRA_API_TOKEN" \
  -X GET \
  -H "Content-Type: application/json" \
  "$JIRA_URL/rest/api/2/search?jql=$(echo "$YOUR_TICKETS_JQL" | jq -sRr @uri)&fields=key,summary,status,priority,created,updated,components&maxResults=$JIRA_MAX_RESULTS" 2>/dev/null || echo '{"issues":[]}')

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
</style>
</head>
<body>
<div class="container">
<h1>🌅 ${DIGEST_PAGE_TITLE}</h1>
EOF

# Add date
echo "<p style=\"color: #7f8c8d; font-size: 1.1em;\"><strong>$(date '+%A, %B %d, %Y')</strong></p>" >> "$OUTPUT_FILE"

# Count items
REVIEW_COUNT=$(echo "$REVIEW_PRS" | jq 'length')
AUTHORED_COUNT=$(echo "$AUTHORED_PRS" | jq '[.[] | select(.isDraft == false)] | length')
BLOCKER_COUNT=$(echo "$BLOCKERS" | jq '.issues | length')
TICKET_COUNT=$(echo "$YOUR_TICKETS" | jq '.issues | length')

# Summary stats
cat >> "$OUTPUT_FILE" << EOF
<div class="summary">
<div class="summary-stat">
<span class="summary-number">$REVIEW_COUNT</span> review requests
</div>
<div class="summary-stat">
<span class="summary-number">$AUTHORED_COUNT</span> authored PRs
</div>
<div class="summary-stat">
<span class="summary-number">$BLOCKER_COUNT</span> blockers
</div>
<div class="summary-stat">
<span class="summary-number">$TICKET_COUNT</span> active tickets
</div>
</div>

<h2>🔍 GitHub Pull Requests</h2>

<h3>PRs Where You're Requested as Reviewer <span class="count">$REVIEW_COUNT</span></h3>
EOF

# Add review request PRs
if [ "$REVIEW_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No pending review requests</div>' >> "$OUTPUT_FILE"
else
    echo "$REVIEW_PRS" | jq -r '.[] |
        "<div class=\"pr\">\n<div class=\"pr-title\"><a href=\"" + .url + "\">" + .title + "</a></div>\n<div class=\"meta\">" + .repository.name + " • Author: " + .author.login + " • Updated: " + (.updatedAt | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add authored PRs
cat >> "$OUTPUT_FILE" << EOF

<h3>PRs You Authored (Open, Non-Draft) <span class="count">$AUTHORED_COUNT</span></h3>
EOF

if [ "$AUTHORED_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No open PRs authored by you</div>' >> "$OUTPUT_FILE"
else
    echo "$AUTHORED_PRS" | jq -r '.[] | select(.isDraft == false) |
        "<div class=\"pr\">\n<div class=\"pr-title\"><a href=\"" + .url + "\">" + .title + "</a></div>\n<div class=\"meta\">" + .repository.name + " • Updated: " + (.updatedAt | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add Jira blockers
cat >> "$OUTPUT_FILE" << EOF

<h2>🚨 ${JIRA_BLOCKERS_HEADING} <span class="count">$BLOCKER_COUNT</span></h2>
EOF
if [ -n "$JIRA_BLOCKERS_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_BLOCKERS_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ "$BLOCKER_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No matching blocker issues</div>' >> "$OUTPUT_FILE"
else
    echo "$BLOCKERS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" '.issues[] |
        "<div class=\"issue blocker\">\n<div><span class=\"label blocker\">" + (.fields.priority.name // "UNDEFINED") + "</span> <span class=\"label new\">" + (.fields.status.name | ascii_upcase) + "</span></div>\n<div class=\"pr-title\"><a href=\"" + $browse + "/" + .key + "\">" + .key + "</a> - " + .fields.summary + "</div>\n<div class=\"meta\">Created: " + (.fields.created | split("T")[0]) + " • Updated: " + (.fields.updated | split("T")[0]) + "</div>\n</div>"
    ' >> "$OUTPUT_FILE"
fi

# Add your active tickets
cat >> "$OUTPUT_FILE" << EOF

<h2>📋 ${JIRA_TICKETS_HEADING} <span class="count">$TICKET_COUNT</span></h2>
EOF
if [ -n "$JIRA_TICKETS_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_TICKETS_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ "$TICKET_COUNT" -eq 0 ]; then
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

# Open in browser automatically (optional - comment out if you don't want this)
# Uncomment ONE of these based on your OS:
# macOS:
# open "$OUTPUT_FILE"
# Linux:
# xdg-open "$OUTPUT_FILE" &
# WSL:
# explorer.exe "$OUTPUT_FILE"
