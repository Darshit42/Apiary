#!/usr/bin/env bash
# Apiary Core — deterministic scanner.
#
# Polls the target repo's issues via `gh`, upserts RAW issue data into `issues`,
# and populates a best-effort `predicted_paths`. ZERO model calls. Runs on
# apiary-scan.timer and manually. It scans; it does not gate or classify.
#
# Invariants:
#   * Idempotent upsert: re-scanning only refreshes raw fields + scanned_at.
#     Classification / lease / attempt state is NEVER reset by a re-scan.
#   * Defensive: if `gh` fails we log and exit 0 so the timer simply retries.
#   * No `claude` anywhere in this file.

set -euo pipefail
APIARY_COMPONENT="scan"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need gh
need jq
need sqlite3
command -v sha256sum >/dev/null 2>&1 && HASH=sha256sum || HASH="shasum -a 256"

REPO="$APIARY_REPO"

# --- helpers ----------------------------------------------------------------

# Escape a string for safe embedding inside single-quoted SQL.
sql_str() { printf "'%s'" "${1//\'/\'\'}"; }

# sha of title+body (NUL-separated to avoid boundary collisions).
content_hash() { printf '%s\0%s' "$1" "$2" | $HASH | cut -d' ' -f1; }

# Best-effort path extraction from free text -> JSON array (advisory only;
# the gh-wrapper enforcer checks the ACTUAL diff at PR time, which is what
# truly protects the repo). Imperfect by design — do not over-engineer.
extract_paths() {
  local text="$1"
  {
    # backticked tokens that look like a path (contain / or a dotted extension)
    printf '%s\n' "$text" | grep -oE '`[^`]+`' 2>/dev/null \
      | tr -d '`' | grep -E '/|\.[A-Za-z0-9]+$' || true
    # bare paths and filenames with a known-ish source extension
    printf '%s\n' "$text" | grep -oE \
      '[A-Za-z0-9_./-]+\.(ts|tsx|js|jsx|mjs|cjs|py|css|scss|less|html|go|rb|rs|java|kt|c|h|cpp|json|ya?ml|toml|sh|sql|md)' \
      2>/dev/null || true
    # explicit src/ or app/ trees
    printf '%s\n' "$text" | grep -oE '(src|app|lib|pkg|internal)/[A-Za-z0-9_./-]+' \
      2>/dev/null || true
  } | sed 's/[[:punct:]]*$//' | awk 'NF' | sort -u \
    | jq -R . | jq -cs .
}

# Is any of the issue's labels in the configured skip list?
has_skip_label() {
  local labels_json="$1" lbl
  for lbl in "${APIARY_SKIP_LABELS[@]}"; do
    if printf '%s' "$labels_json" | jq -e --arg l "$lbl" \
         'any(.[]; (. // "") == $l)' >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# --- fetch ------------------------------------------------------------------

fetch_issues() {
  # $1 = state, $2 = limit. Emits compact JSON array; on failure emits nothing.
  local state="$1" limit="$2"
  gh issue list --repo "$REPO" --state "$state" --limit "$limit" \
     --json number,title,body,labels,state,updatedAt,url 2>/dev/null
}

main() {
  log "scan cycle start for $REPO"

  local open_json closed_json
  if ! open_json="$(fetch_issues open 1000)"; then
    log "WARN: gh failed fetching open issues (auth/rate limit?); exiting 0 for retry"
    exit 0
  fi
  # Closed pull is best-effort; failure here is non-fatal.
  closed_json="$(fetch_issues closed "$APIARY_SCAN_CLOSED_LIMIT" || echo '[]')"
  [[ -n "$closed_json" ]] || closed_json='[]'
  [[ -n "$open_json"   ]] || open_json='[]'

  # Merge, de-dupe by number (open wins if somehow both). Slurp two arrays
  # from one stream to stay portable (no process substitution).
  local all_json
  all_json="$(printf '%s\n%s\n' "$open_json" "$closed_json" \
                | jq -cs 'add | unique_by(.number)')"

  local seen=0 new=0 updated=0
  local count; count="$(printf '%s' "$all_json" | jq 'length')"

  local i
  for ((i = 0; i < count; i++)); do
    local row number title body labels state url
    row="$(printf '%s' "$all_json" | jq -c ".[$i]")"
    number="$(jq -r '.number'          <<<"$row")"
    title="$( jq -r '.title // ""'     <<<"$row")"
    body="$(  jq -r '.body  // ""'     <<<"$row")"
    labels="$(jq -c '[.labels[].name]' <<<"$row")"
    state="$( jq -r '.state'           <<<"$row" | tr '[:upper:]' '[:lower:]')"
    url="$(   jq -r '.url   // ""'      <<<"$row")"

    local chash ppaths eligible
    chash="$(content_hash "$title" "$body")"
    ppaths="$(extract_paths "$title"$'\n'"$body")"
    if has_skip_label "$labels"; then eligible=0; else eligible=1; fi

    # New vs update bookkeeping (purely informational).
    local exists
    exists="$(db "SELECT 1 FROM issues WHERE repo=$(sql_str "$REPO") AND number=$number LIMIT 1;")"
    [[ -n "$exists" ]] && updated=$((updated+1)) || new=$((new+1))
    seen=$((seen+1))

    # Idempotent upsert. ON CONFLICT updates ONLY raw/derived fields and a
    # carefully-managed needs_reclassify; it never touches other tables and
    # never resets a prior decision. needs_reclassify is sticky and only
    # rises when content changed *and* a decision already exists.
    db <<SQL
INSERT INTO issues (repo, number, title, body, labels, state, url,
                    predicted_paths, content_hash, eligible, needs_reclassify, scanned_at)
VALUES ($(sql_str "$REPO"), $number, $(sql_str "$title"), $(sql_str "$body"),
        $(sql_str "$labels"), $(sql_str "$state"), $(sql_str "$url"),
        $(sql_str "$ppaths"), $(sql_str "$chash"), $eligible, 0, datetime('now'))
ON CONFLICT(repo, number) DO UPDATE SET
    title            = excluded.title,
    body             = excluded.body,
    labels           = excluded.labels,
    state            = excluded.state,
    url              = excluded.url,
    predicted_paths  = excluded.predicted_paths,
    eligible         = excluded.eligible,
    needs_reclassify = CASE
        WHEN issues.content_hash IS NOT excluded.content_hash
             AND EXISTS (SELECT 1 FROM decisions d WHERE d.issue_id = issues.id)
        THEN 1 ELSE issues.needs_reclassify END,
    content_hash     = excluded.content_hash,
    scanned_at       = datetime('now');
SQL
  done

  log "scan cycle done: seen=$seen new=$new updated=$updated"
}

main "$@"
