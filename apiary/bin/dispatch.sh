#!/usr/bin/env bash
# Apiary Core — dispatch (leasing + assignment). Pure deterministic bookkeeping.
#
# Selects route=fleet issues with no active lease, atomically claims one per free
# agent slot, and records the assignment. It does NOT spawn agents or call claude
# (that is Stage 6) and it does NOT reclaim stale leases (that is Stage 7, the
# single owner of reclamation).
#
# ATOMICITY IS SQLITE'S JOB, NOT BASH'S. We never SELECT-then-INSERT to avoid a
# double claim; we attempt the held-lease INSERT inside a BEGIN IMMEDIATE
# transaction and let the partial unique indexes reject a racing loser. The
# loser catches the constraint violation and skips — no error exit.

set -euo pipefail
APIARY_COMPONENT="dispatch"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need sqlite3
need jq

branch_for() { printf '%s%s' "$APIARY_BRANCH_PREFIX" "$1"; }

# Ensure the configured number of agent slots exist (idle by default).
ensure_agents() {
  local i
  for ((i = 1; i <= APIARY_MAX_AGENTS; i++)); do
    db "INSERT OR IGNORE INTO agents(agent_id, state) VALUES('agent-$i', 'idle');"
  done
}

# Does work for this issue already exist outside our DB? (read-only)
# Sets FOUND_PR_URL when an open PR is found. Returns 0 if any work exists.
work_exists() {
  local number="$1" branch="$2" pr=""
  FOUND_PR_URL=""
  if command -v gh >/dev/null 2>&1; then
    pr="$(gh pr list --repo "$APIARY_REPO" --head "$branch" --state open \
            --json url 2>/dev/null | jq -r '.[0].url // empty' 2>/dev/null || true)"
  fi
  if [[ -n "$pr" ]]; then FOUND_PR_URL="$pr"; return 0; fi
  if [[ -d "$APIARY_REPO_PATH/.git" ]]; then
    if git -C "$APIARY_REPO_PATH" show-ref --verify --quiet "refs/heads/$branch"; then
      return 0
    fi
    if git -C "$APIARY_REPO_PATH" ls-remote --exit-code --heads origin "$branch" \
         >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

# Record (once) that an attempt already exists for an issue we are skipping.
record_existing() {  # issue_id branch pr_url
  local exists
  exists="$(db "SELECT 1 FROM fix_attempts WHERE issue_id=$1 LIMIT 1;")"
  [[ -n "$exists" ]] && return 0          # already recorded; stay idempotent
  local outcome="took_by_hand"
  [[ -n "$3" ]] && outcome="pr_opened"
  db "INSERT INTO fix_attempts(issue_id, agent_id, branch, pr_url, outcome)
      VALUES($1, 'preexisting', $(sql_str "$2"),
             $( [[ -n "$3" ]] && sql_str "$3" || echo NULL ), $(sql_str "$outcome"));"
}

# Atomic claim: lease + agent assignment + pending fix_attempt in ONE
# transaction. Returns non-zero if a unique index rejects the claim (raced) or
# anything else fails — leaving no half-claim (rolled back).
try_claim() {  # issue_id agent_id branch
  sqlite3 -bail "$APIARY_DB" <<SQL 2>/dev/null
PRAGMA busy_timeout=10000;
BEGIN IMMEDIATE;
INSERT INTO leases(issue_id, agent_id, acquired_at, expires_at, status)
  VALUES($1, $(sql_str "$2"), datetime('now'),
         datetime('now', '+$APIARY_LEASE_TTL seconds'), 'held');
UPDATE agents SET state='working', current_issue=$1, last_heartbeat=datetime('now')
  WHERE agent_id=$(sql_str "$2") AND state='idle';
INSERT INTO fix_attempts(issue_id, agent_id, branch, outcome)
  VALUES($1, $(sql_str "$2"), $(sql_str "$3"), 'pending');
COMMIT;
SQL
}

main() {
  ensure_agents

  local held free
  held="$(db "SELECT COUNT(*) FROM leases WHERE status='held';")"
  free=$(( APIARY_MAX_AGENTS - held ))
  if (( free <= 0 )); then
    log "no free agent slots (held=$held, max=$APIARY_MAX_AGENTS); nothing to dispatch"
    return
  fi
  log "dispatch start: free_slots=$free"

  # Candidates: finalized fleet route, issue open, no held lease. Deterministic
  # order: high-confidence (unflagged) first, then oldest issue number.
  local candidates
  candidates="$(db <<'SQL'
SELECT i.id, i.number
FROM issues i
JOIN decisions d ON d.issue_id = i.id
WHERE d.superseded = 0 AND d.status = 'final' AND d.route = 'fleet'
  AND i.state = 'open'
  AND NOT EXISTS (SELECT 1 FROM leases l WHERE l.issue_id = i.id AND l.status='held')
ORDER BY d.low_confidence_review ASC, i.number ASC;
SQL
)"
  [[ -n "$candidates" ]] || { log "no fleet candidates available"; return; }

  local claimed=0 line id number branch agent
  while IFS='|' read -r id number; do
    [[ -n "$id" ]] || continue
    (( claimed >= free )) && break

    branch="$(branch_for "$number")"

    # Idempotency against the outside world: never open a second PR.
    if work_exists "$number" "$branch"; then
      record_existing "$id" "$branch" "${FOUND_PR_URL:-}"
      log "issue #$number: work already exists (${FOUND_PR_URL:-branch $branch}); skipping"
      continue
    fi

    # Grab a free agent slot (advisory; the per-agent unique index is final).
    agent="$(db "SELECT agent_id FROM agents WHERE state='idle' ORDER BY agent_id LIMIT 1;")"
    [[ -n "$agent" ]] || { log "no idle agent slot; stopping"; break; }

    if try_claim "$id" "$agent" "$branch"; then
      claimed=$(( claimed + 1 ))
      log "issue #$number CLAIMED by $agent (branch $branch, lease TTL ${APIARY_LEASE_TTL}s)"
    else
      log "issue #$number claim lost to a race or failed; skipping"
    fi
  done <<< "$candidates"

  log "dispatch done: claimed=$claimed"
}

main "$@"
