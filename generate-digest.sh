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
: "${JIRA_ASSIGNED_HEADING:=Jira: Assigned to You}"
: "${JIRA_ASSIGNED_DESCRIPTION:=}"
: "${JIRA_REPORTED_HEADING:=Jira: Reported by You}"
: "${JIRA_REPORTED_DESCRIPTION:=}"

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
[ -z "${ASSIGNED_TICKETS_JQL:-}" ] && missing+=(ASSIGNED_TICKETS_JQL)
[ -z "${REPORTED_TICKETS_JQL:-}" ] && missing+=(REPORTED_TICKETS_JQL)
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
          fields: ["key", "summary", "status", "priority", "issuetype", "created", "updated", "components"]}')
    curl -sS -o "$bodyf" -w '%{http_code}' -u "$JIRA_EMAIL:$JIRA_API_TOKEN" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        -X POST \
        "${JIRA_URL%/}/rest/api/3/search/jql" \
        -d "$payload" 2>"$errf"
}

echo "Collecting data for morning digest..."

# --- RTK token savings ---
echo "Running rtk gain..."
RTK_GAIN_HTML=""
RTK_GAIN_ERR=""
set +e
rtk_out=$(rtk gain 2>&1)
rtk_rc=$?
set -e
if [ "$rtk_rc" -ne 0 ]; then
    RTK_GAIN_ERR="$(html_escape "rtk gain failed (exit $rtk_rc): $rtk_out")"
else
    RTK_GAIN_HTML="$(html_escape "$rtk_out")"
fi

# Structured RTK data for period and cost calculation
RTK_PERIOD=""
RTK_INPUT_M="" RTK_OUTPUT_M="" RTK_SAVED_M="" RTK_SAVED_PCT=""
RTK_INPUT_COST="" RTK_OUTPUT_COST="" RTK_SAVED_COST=""
if [ "$rtk_rc" -eq 0 ]; then
    set +e
    rtk_json=$(rtk gain --format json --all 2>/dev/null)
    rtk_json_rc=$?
    set -e
    if [ "$rtk_json_rc" -eq 0 ] && echo "$rtk_json" | jq -e '.summary' >/dev/null 2>&1; then
        _rtk_start=$(echo "$rtk_json" | jq -r 'if (.daily | length) > 0 then .daily[0].date else "" end')
        _rtk_end=$(echo "$rtk_json" | jq -r 'if (.daily | length) > 0 then .daily[-1].date else "" end')
        if [ -n "$_rtk_start" ]; then
            RTK_PERIOD="$(date -d "$_rtk_start" '+%b %d, %Y') – $(date -d "$_rtk_end" '+%b %d, %Y')"
        fi
        RTK_INPUT_M=$(echo "$rtk_json" | jq -r '.summary.total_input / 1000000 * 10 | round / 10')
        RTK_OUTPUT_M=$(echo "$rtk_json" | jq -r '.summary.total_output / 1000000 * 10 | round / 10')
        RTK_SAVED_M=$(echo "$rtk_json" | jq -r '.summary.total_saved / 1000000 * 10 | round / 10')
        RTK_SAVED_PCT=$(echo "$rtk_json" | jq -r '.summary.avg_savings_pct * 10 | round / 10')
        RTK_INPUT_COST=$(echo "$rtk_json" | jq -r '.summary.total_input * 3 / 1000000 * 100 | round / 100')
        RTK_OUTPUT_COST=$(echo "$rtk_json" | jq -r '.summary.total_output * 15 / 1000000 * 100 | round / 100')
        RTK_SAVED_COST=$(echo "$rtk_json" | jq -r '.summary.total_saved * 3 / 1000000 * 100 | round / 100')
        RTK_MONTHLY_HTML=$(echo "$rtk_json" | jq -r '
            def month_name: if . == 1 then "Jan" elif . == 2 then "Feb" elif . == 3 then "Mar"
                elif . == 4 then "Apr" elif . == 5 then "May" elif . == 6 then "Jun"
                elif . == 7 then "Jul" elif . == 8 then "Aug" elif . == 9 then "Sep"
                elif . == 10 then "Oct" elif . == 11 then "Nov" else "Dec" end;
            .monthly[] |
            (.month | split("-")) as $p |
            ($p[1] | tonumber | month_name) as $mn |
            ((.input_tokens * 3 + .output_tokens * 15) / 1000000 * 100 | round / 100) as $tc |
            (.saved_tokens * 3 / 1000000 * 100 | round / 100) as $sc |
            (.savings_pct * 10 | round / 10) as $sp |
            "<div class=\"rtk-cost-item\"><div class=\"rtk-cost-label\">" + $mn + " " + $p[0] + "</div><div class=\"rtk-cost-tokens\">≈$" + ($tc | tostring) + " spent</div><div class=\"rtk-cost-dollars\">≈$" + ($sc | tostring) + " saved (" + ($sp | tostring) + "%)</div></div>"
        ' 2>/dev/null || echo "")
        # Upsert current month into snapshots file on every digest run
        _SNAP_FILE="${OUTPUT_DIR}/monthly-snapshots.json"
        _cur_month=$(date '+%Y-%m')
        _cur_data=$(echo "$rtk_json" | jq -c --arg m "$_cur_month" '.monthly[] | select(.month == $m)' 2>/dev/null || echo "")
        if [ -n "$_cur_data" ] && [ "$_cur_data" != "null" ]; then
            _snap=$(echo "$_cur_data" | jq -c --arg ts "$(date -Iseconds)" '. + {captured_at: $ts}')
            if [ -f "$_SNAP_FILE" ]; then
                _upd=$(jq --argjson s "$_snap" \
                    '[.[] | select(.month != $s.month)] + [$s] | sort_by(.month)' \
                    "$_SNAP_FILE" 2>/dev/null)
            else
                _upd="[$_snap]"
            fi
            [ -n "$_upd" ] && printf '%s\n' "$_upd" > "$_SNAP_FILE"
        fi
    fi
fi

# Read monthly snapshots (current month updated every digest run; past months are final)
RTK_SNAPSHOT_HTML=""
SNAPSHOT_FILE="${OUTPUT_DIR}/monthly-snapshots.json"
CURRENT_MONTH=$(date '+%Y-%m')
if [ -f "$SNAPSHOT_FILE" ]; then
    RTK_SNAPSHOT_HTML=$(jq -r --arg cur "$CURRENT_MONTH" '
        def month_name: if . == 1 then "Jan" elif . == 2 then "Feb" elif . == 3 then "Mar"
            elif . == 4 then "Apr" elif . == 5 then "May" elif . == 6 then "Jun"
            elif . == 7 then "Jul" elif . == 8 then "Aug" elif . == 9 then "Sep"
            elif . == 10 then "Oct" elif . == 11 then "Nov" else "Dec" end;
        reverse[] |
        (.month | split("-")) as $p |
        ($p[1] | tonumber | month_name) as $mn |
        ((.input_tokens * 3 + .output_tokens * 15) / 1000000 * 100 | round / 100) as $tc |
        (.saved_tokens * 3 / 1000000 * 100 | round / 100) as $sc |
        (.savings_pct * 10 | round / 10) as $sp |
        (.captured_at | split("T")[0]) as $cap |
        (if .month == $cur then "(live)" else "(final)" end) as $lbl |
        "<div class=\"rtk-cost-item\"><div class=\"rtk-cost-label\">" + $mn + " " + $p[0] + " <span style=\"font-weight:400;opacity:0.7\">" + $lbl + "</span></div><div class=\"rtk-cost-tokens\">≈$" + ($tc | tostring) + " spent</div><div class=\"rtk-cost-dollars\">≈$" + ($sc | tostring) + " saved (" + ($sp | tostring) + "%) · " + (if $lbl == "(live)" then "as of " else "captured " end) + $cap + "</div></div>"
    ' "$SNAPSHOT_FILE" 2>/dev/null || echo "")
fi

REVIEW_PRS_ERR=""
AUTHORED_PRS_ERR=""
BLOCKERS_ERR=""
ASSIGNED_TICKETS_ERR=""
REPORTED_TICKETS_ERR=""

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

# --- Jira: assigned tickets ---
echo "Fetching Jira tickets assigned to you..."
bodyf=$(mktemp)
errf=$(mktemp)
set +e
code=$(jira_jql_search_http_code "$ASSIGNED_TICKETS_JQL" "$bodyf" "$errf")
curl_rc=$?
set -e
body=$(cat "$bodyf" 2>/dev/null || true)
rm -f "$bodyf"
if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
    ASSIGNED_TICKETS='{"issues":[]}'
    ASSIGNED_TICKETS_ERR="$(html_escape "$(clip_msg "curl failed (exit $curl_rc, HTTP ${code:-?}). $(cat "$errf" 2>/dev/null) $body")")"
elif [ "$code" != "200" ]; then
    ASSIGNED_TICKETS='{"issues":[]}'
    jem=$(echo "$body" | jq -r '([.errorMessages[]?] + (if (.errors | type) == "object" then [.errors | to_entries[] | "\(.key): \(.value)"] else [] end)) | join("; ")' 2>/dev/null || true)
    if [ -n "$jem" ] && [ "$jem" != "null" ]; then
        ASSIGNED_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $jem")")"
    else
        ASSIGNED_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $(cat "$errf" 2>/dev/null) $body")")"
    fi
elif ! echo "$body" | jq -e '.issues | type == "array"' >/dev/null 2>&1; then
    ASSIGNED_TICKETS='{"issues":[]}'
    ASSIGNED_TICKETS_ERR="$(html_escape "$(clip_msg "Unexpected Jira JSON (no .issues array): $body")")"
else
    ASSIGNED_TICKETS="$body"
fi
rm -f "$errf"

# --- Jira: reported tickets (not assigned to you) ---
echo "Fetching Jira tickets reported by you..."
bodyf=$(mktemp)
errf=$(mktemp)
set +e
code=$(jira_jql_search_http_code "$REPORTED_TICKETS_JQL" "$bodyf" "$errf")
curl_rc=$?
set -e
body=$(cat "$bodyf" 2>/dev/null || true)
rm -f "$bodyf"
if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
    REPORTED_TICKETS='{"issues":[]}'
    REPORTED_TICKETS_ERR="$(html_escape "$(clip_msg "curl failed (exit $curl_rc, HTTP ${code:-?}). $(cat "$errf" 2>/dev/null) $body")")"
elif [ "$code" != "200" ]; then
    REPORTED_TICKETS='{"issues":[]}'
    jem=$(echo "$body" | jq -r '([.errorMessages[]?] + (if (.errors | type) == "object" then [.errors | to_entries[] | "\(.key): \(.value)"] else [] end)) | join("; ")' 2>/dev/null || true)
    if [ -n "$jem" ] && [ "$jem" != "null" ]; then
        REPORTED_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $jem")")"
    else
        REPORTED_TICKETS_ERR="$(html_escape "$(clip_msg "HTTP $code — $(cat "$errf" 2>/dev/null) $body")")"
    fi
elif ! echo "$body" | jq -e '.issues | type == "array"' >/dev/null 2>&1; then
    REPORTED_TICKETS='{"issues":[]}'
    REPORTED_TICKETS_ERR="$(html_escape "$(clip_msg "Unexpected Jira JSON (no .issues array): $body")")"
else
    REPORTED_TICKETS="$body"
fi
rm -f "$errf"

REVIEW_COUNT=$(echo "$REVIEW_PRS" | jq 'length' 2>/dev/null || echo 0)
AUTHORED_COUNT=$(echo "$AUTHORED_PRS" | jq '[.[] | select(.isDraft == false)] | length' 2>/dev/null || echo 0)
BLOCKER_COUNT=$(echo "$BLOCKERS" | jq '.issues | length' 2>/dev/null || echo 0)
ASSIGNED_COUNT=$(echo "$ASSIGNED_TICKETS" | jq '.issues | length' 2>/dev/null || echo 0)
REPORTED_COUNT=$(echo "$REPORTED_TICKETS" | jq '.issues | length' 2>/dev/null || echo 0)

SN_REV=$(digest_stat_number "$REVIEW_PRS_ERR" "$REVIEW_COUNT")
SN_AUTH=$(digest_stat_number "$AUTHORED_PRS_ERR" "$AUTHORED_COUNT")
SN_BLK=$(digest_stat_number "$BLOCKERS_ERR" "$BLOCKER_COUNT")
SN_ASSIGNED=$(digest_stat_number "$ASSIGNED_TICKETS_ERR" "$ASSIGNED_COUNT")
SN_REPORTED=$(digest_stat_number "$REPORTED_TICKETS_ERR" "$REPORTED_COUNT")
CB_REV=$(digest_count_badge "$REVIEW_PRS_ERR" "$REVIEW_COUNT")
CB_AUTH=$(digest_count_badge "$AUTHORED_PRS_ERR" "$AUTHORED_COUNT")
CB_BLK=$(digest_count_badge "$BLOCKERS_ERR" "$BLOCKER_COUNT")
CB_ASSIGNED=$(digest_count_badge "$ASSIGNED_TICKETS_ERR" "$ASSIGNED_COUNT")
CB_REPORTED=$(digest_count_badge "$REPORTED_TICKETS_ERR" "$REPORTED_COUNT")

DIGEST_DATE="$(date '+%A, %B %d, %Y')"
LAST_UPDATED="$(date '+%Y-%m-%d %H:%M:%S %Z')"
LAST_UPDATED_ISO="$(date '+%Y-%m-%dT%H:%M:%S%:z')"
SCRIPT_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
REFRESH_CMD_LINE="/bin/bash $(printf %q "$SCRIPT_PATH")"
REFRESH_CMD_HTML="$(html_escape "$REFRESH_CMD_LINE")"

# Reusable jq filter for rendering Jira issues grouped by type.
# Epics & Features are shown in their own sub-section (with h3 headers) only when
# both groups are non-empty; otherwise issues are rendered flat without headers.
# Args: --arg browse <url-prefix>  --arg divclass <extra CSS class, or "" for auto>
JQ_ISSUES_GROUPED='
def pclass:
  (.fields.priority.name // "" | ascii_downcase |
   if   . == "blocker"  then "blocker"
   elif . == "critical" then "critical"
   elif . == "major"    then "major"
   elif . == "minor"    then "minor"
   elif . == "trivial"  then "trivial"
   else "p-other" end);
def itclass:
  (.fields.issuetype.name // "" |
   if   test("(?i)bug")          then "it-bug"
   elif test("(?i)task|sub-task") then "it-task"
   elif test("(?i)story")        then "it-story"
   elif test("(?i)epic")         then "it-epic"
   elif test("(?i)feature")      then "it-feature"
   elif test("(?i)strat")        then "it-strat"
   elif test("(?i)rfe")          then "it-rfe"
   else "it-other" end);
def card:
  "<div class=\"issue " +
  (if $divclass != "" then $divclass
   elif .fields.status.name == "In Progress" then "in-progress"
   else "" end) +
  "\">\n<div>" +
  "<span class=\"label " + pclass + "\">" + (.fields.priority.name // "?") + "</span> " +
  "<span class=\"label status-lbl\">" + (.fields.status.name | ascii_upcase) + "</span> " +
  "<span class=\"label " + itclass + "\">" + (.fields.issuetype.name // "?") + "</span>" +
  "</div>\n<div class=\"pr-title\"><a href=\"" + $browse + "/" + .key + "\">" + .key + "</a> - " + .fields.summary + "</div>" +
  "\n<div class=\"meta\">Created: " + (.fields.created | split("T")[0]) + " • Updated: " + (.fields.updated | split("T")[0]) + "</div>\n</div>";
[.issues[] | select(.fields.issuetype.name | test("(?i)epic|feature"))] as $ef |
[.issues[] | select(.fields.issuetype.name | test("(?i)epic|feature") | not)] as $other |
if (($ef | length) > 0) and (($other | length) > 0) then
  "<h3>Epics &amp; Features <span class=\"count\">\($ef | length)</span></h3>",
  ($ef[] | card),
  "<h3>Tasks &amp; Other <span class=\"count\">\($other | length)</span></h3>",
  ($other[] | card)
else
  .issues[] | card
end
'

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
/* Priority */
.label.blocker  { background: #c0392b; color: white; }
.label.critical { background: #e67e22; color: white; }
.label.major    { background: #f39c12; color: white; }
.label.minor    { background: #3498db; color: white; }
.label.trivial  { background: #bdc3c7; color: #555; }
.label.p-other  { background: #95a5a6; color: white; }
/* Status */
.label.in-progress { background: #f39c12; color: white; }
.label.status-lbl  { background: #7f8c8d; color: white; }
/* Issue type */
.label.it-bug     { background: #c0392b; color: white; }
.label.it-task    { background: #2980b9; color: white; }
.label.it-story   { background: #27ae60; color: white; }
.label.it-epic    { background: #8e44ad; color: white; }
.label.it-feature { background: #16a085; color: white; }
.label.it-strat   { background: #2c3e50; color: white; }
.label.it-rfe     { background: #d35400; color: white; }
.label.it-other   { background: #7f8c8d; color: white; }
a { color: #3498db; text-decoration: none; font-weight: 500; }
a:hover { text-decoration: underline; }
.rtk-section { background: #f0fdf4; border-left: 4px solid #27ae60; padding: 15px 18px; margin: 12px 0 20px 0; border-radius: 4px; }
.rtk-section pre { margin: 0; font-size: 0.82em; font-family: 'SFMono-Regular', Consolas, 'Liberation Mono', Menlo, monospace; white-space: pre; overflow-x: auto; color: #2c3e50; line-height: 1.5; }
.rtk-period { font-size: 0.9em; color: #34495e; margin: 0 0 10px 0; }
.rtk-cost { display: flex; flex-wrap: wrap; gap: 10px; margin: 0 0 12px 0; }
.rtk-cost-item { flex: 1; min-width: 130px; background: #fff; border: 1px solid #d1fae5; border-radius: 6px; padding: 10px 14px; }
.rtk-cost-item.saved { background: #f0fdf4; border-color: #86efac; }
.rtk-cost-label { font-size: 0.78em; color: #6b7280; text-transform: uppercase; letter-spacing: 0.05em; margin-bottom: 4px; }
.rtk-cost-tokens { font-size: 1.05em; font-weight: 600; color: #1f2937; }
.rtk-cost-dollars { font-size: 0.88em; color: #6b7280; margin-top: 2px; }
.rtk-cost-item.saved .rtk-cost-dollars { color: #16a34a; font-weight: 600; }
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

if [ -n "$REVIEW_PRS_ERR$AUTHORED_PRS_ERR$BLOCKERS_ERR$ASSIGNED_TICKETS_ERR$REPORTED_TICKETS_ERR" ]; then
    cat >> "$OUTPUT_FILE" << 'WARN_TOP'
<div class="digest-warnings">
<h2>⚠ Some data sources failed</h2>
<p>The rest of the digest still ran. Fix auth, JQL, or network, then re-run the script. Hints: <code>gh auth status</code>, Atlassian API token, <code>JIRA_URL</code>, and cron <code>PATH</code> for <code>gh</code> / <code>curl</code> / <code>jq</code>.</p>
<ul>
WARN_TOP
    [ -n "$REVIEW_PRS_ERR" ] && printf '  <li><strong>GitHub — review requests:</strong> %s</li>\n' "$REVIEW_PRS_ERR" >> "$OUTPUT_FILE"
    [ -n "$AUTHORED_PRS_ERR" ] && printf '  <li><strong>GitHub — authored PRs:</strong> %s</li>\n' "$AUTHORED_PRS_ERR" >> "$OUTPUT_FILE"
    [ -n "$BLOCKERS_ERR" ] && printf '  <li><strong>Jira — blockers query:</strong> %s</li>\n' "$BLOCKERS_ERR" >> "$OUTPUT_FILE"
    [ -n "$ASSIGNED_TICKETS_ERR" ] && printf '  <li><strong>Jira — assigned tickets query:</strong> %s</li>\n' "$ASSIGNED_TICKETS_ERR" >> "$OUTPUT_FILE"
    [ -n "$REPORTED_TICKETS_ERR" ] && printf '  <li><strong>Jira — reported tickets query:</strong> %s</li>\n' "$REPORTED_TICKETS_ERR" >> "$OUTPUT_FILE"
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
${SN_ASSIGNED} assigned tickets
</div>
<div class="summary-stat">
${SN_REPORTED} reported tickets
</div>
</div>
EOF

# RTK Token Savings section
if [ -n "$RTK_GAIN_ERR" ]; then
    printf '<h2>&#9889; RTK Token Savings</h2>\n<div class="fetch-error"><strong>Could not load RTK stats</strong><br/>%s</div>\n\n' "$RTK_GAIN_ERR" >> "$OUTPUT_FILE"
elif [ -n "$RTK_GAIN_HTML" ]; then
    printf '<h2>&#9889; RTK Token Savings</h2>\n' >> "$OUTPUT_FILE"
    if [ -n "$RTK_PERIOD" ]; then
        printf '<p class="rtk-period">Period: <strong>%s</strong><span style="color:#95a5a6;font-size:0.85em;margin-left:12px;">Sonnet rates: $3/MTok in · $15/MTok out</span></p>\n' \
            "$(html_escape "$RTK_PERIOD")" >> "$OUTPUT_FILE"
    fi
    if [ -n "$RTK_INPUT_M" ]; then
        cat >> "$OUTPUT_FILE" << RTKEOF
<div class="rtk-cost">
<div class="rtk-cost-item">
<div class="rtk-cost-label">Input tokens</div>
<div class="rtk-cost-tokens">${RTK_INPUT_M}M</div>
<div class="rtk-cost-dollars">≈\$${RTK_INPUT_COST}</div>
</div>
<div class="rtk-cost-item">
<div class="rtk-cost-label">Output tokens</div>
<div class="rtk-cost-tokens">${RTK_OUTPUT_M}M</div>
<div class="rtk-cost-dollars">≈\$${RTK_OUTPUT_COST}</div>
</div>
<div class="rtk-cost-item saved">
<div class="rtk-cost-label">Saved by RTK</div>
<div class="rtk-cost-tokens">${RTK_SAVED_M}M (${RTK_SAVED_PCT}%)</div>
<div class="rtk-cost-dollars">≈\$${RTK_SAVED_COST}</div>
</div>
</div>
RTKEOF
    fi
    if [ -n "$RTK_MONTHLY_HTML" ]; then
        printf '<p class="rtk-period" style="margin-top:8px">This period — by month</p>\n<div class="rtk-cost">\n%s\n</div>\n' \
            "$RTK_MONTHLY_HTML" >> "$OUTPUT_FILE"
    fi
    if [ -n "$RTK_SNAPSHOT_HTML" ]; then
        printf '<p class="rtk-period" style="margin-top:8px">Historical snapshots</p>\n<div class="rtk-cost">\n%s\n</div>\n' \
            "$RTK_SNAPSHOT_HTML" >> "$OUTPUT_FILE"
    fi
    printf '<div class="rtk-section"><pre>%s</pre></div>\n\n' "$RTK_GAIN_HTML" >> "$OUTPUT_FILE"
fi

cat >> "$OUTPUT_FILE" << EOF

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
    echo "$BLOCKERS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" --arg divclass "blocker" "$JQ_ISSUES_GROUPED" >> "$OUTPUT_FILE"
fi

# Add assigned tickets
cat >> "$OUTPUT_FILE" << EOF

<h2>📋 ${JIRA_ASSIGNED_HEADING} ${CB_ASSIGNED}</h2>
EOF
if [ -n "$JIRA_ASSIGNED_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_ASSIGNED_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ -n "$ASSIGNED_TICKETS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load assigned tickets (Jira)</strong><br/>%s</div>\n' "$ASSIGNED_TICKETS_ERR" >> "$OUTPUT_FILE"
elif [ "$ASSIGNED_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No tickets assigned to you</div>' >> "$OUTPUT_FILE"
else
    echo "$ASSIGNED_TICKETS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" --arg divclass "" "$JQ_ISSUES_GROUPED" >> "$OUTPUT_FILE"
fi

# Add reported tickets
cat >> "$OUTPUT_FILE" << EOF

<h2>📝 ${JIRA_REPORTED_HEADING} ${CB_REPORTED}</h2>
EOF
if [ -n "$JIRA_REPORTED_DESCRIPTION" ]; then
    echo "<p style=\"color: #7f8c8d; font-size: 0.95em;\"><em>${JIRA_REPORTED_DESCRIPTION}</em></p>" >> "$OUTPUT_FILE"
fi

if [ -n "$REPORTED_TICKETS_ERR" ]; then
    printf '<div class="fetch-error"><strong>Could not load reported tickets (Jira)</strong><br/>%s</div>\n' "$REPORTED_TICKETS_ERR" >> "$OUTPUT_FILE"
elif [ "$REPORTED_COUNT" -eq 0 ]; then
    echo '<div class="empty">✓ No tickets reported by you (that are unassigned to you)</div>' >> "$OUTPUT_FILE"
else
    echo "$REPORTED_TICKETS" | jq -r --arg browse "$JIRA_BROWSE_PREFIX" --arg divclass "" "$JQ_ISSUES_GROUPED" >> "$OUTPUT_FILE"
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
if [ -n "$REVIEW_PRS_ERR$AUTHORED_PRS_ERR$BLOCKERS_ERR$ASSIGNED_TICKETS_ERR$REPORTED_TICKETS_ERR" ]; then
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
