# Morning Digest

Generates a local HTML digest of GitHub PRs (review requests + your open PRs) and Jira issues from two JQL queries. Intended for a daily cron job and a single bookmarkable output file.

## Setup

1. Install [GitHub CLI](https://cli.github.com/) (`gh`) and authenticate (`gh auth login`). For cron, use `gh auth login` once or set `GH_TOKEN` in your config.

2. Create an [Atlassian API token](https://id.atlassian.com/manage-profile/security/api-tokens). The script calls Jira’s **REST API v3** enhanced search (`POST /rest/api/3/search/jql`); the old `/rest/api/2/search` endpoint returns HTTP 410 on current Jira Cloud.

3. Copy the example config and edit it:

   ```bash
   cp .morning-digest-config.example ~/.morning-digest-config
   chmod 600 ~/.morning-digest-config
   ```

   Or keep the file next to the script as `.morning-digest-config`. You can also set `MORNING_DIGEST_CONFIG` to any path.

4. Run:

   ```bash
   chmod +x generate-digest.sh
   ./generate-digest.sh
   ```

5. Open the printed `file://` path, or use the default output under `OUTPUT_DIR` / `OUTPUT_FILENAME` (see the example file).

## Configuration

All behavior is driven by the config file. Required variables:

| Variable | Purpose |
|----------|---------|
| `GITHUB_USERNAME` | GitHub user for `gh search prs` |
| `JIRA_EMAIL` | Jira login email (REST auth) |
| `JIRA_URL` | Jira Cloud base URL, e.g. `https://your-org.atlassian.net` |
| `JIRA_API_TOKEN` | Atlassian API token |
| `BLOCKER_JQL` | JQL for the first Jira section |
| `YOUR_TICKETS_JQL` | JQL for your tickets section |

Optional variables (defaults in the script): `OUTPUT_DIR`, `OUTPUT_FILENAME`, `GH_PR_LIMIT`, `JIRA_MAX_RESULTS`, `DIGEST_PAGE_TITLE`, section headings/descriptions, `GH_TOKEN`.

See `.morning-digest-config.example` for the full list and comments.

## When something fails

The digest HTML is still written. A **yellow banner** lists every failed source with a short message (stderr from `gh`, HTTP status and Jira error text from `curl`, etc.). Each affected section has a **red box** with the same detail. Summary numbers show **—** for failed sources. Messages are truncated and HTML-escaped. If you use cron, the script also prints a one-line **WARNING** to stderr so logs flag partial failures.

## Cron example

```cron
30 8 * * * set -a && . "$HOME/.morning-digest-config" && set +a && /bin/bash /path/to/generate-digest.sh >> /path/to/cron.log 2>&1
```

Use your real paths; ensure `PATH` includes `gh`, `curl`, and `jq` if needed.
