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

# Has work for this issue already produced a PR? Returns 0 (skip) only when an
# OPEN PR exists upstream, or a prior attempt already reached pr_opened/merged.
# A BARE branch with no PR is NOT a skip: that is a reclaimable prior attempt
# that the agent will reuse (Stage 7 reclaim path), not duplicate.
work_exists() {
  local id="$1" branch="$2"
  FOUND_PR_URL="$(gh_open_pr_url "$branch")"
  [[ -n "$FOUND_PR_URL" ]] && return 0
  local done
  done="$(db "SELECT 1 FROM fix_attempts WHERE issue_id=$id
              AND outcome IN ('pr_opened','merged') LIMIT 1;")"
  [[ -n "$done" ]] && return 0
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

# Coordination read (stigmergy): echo "#<n> (<shared file>)" of the first
# in-flight (held) claim whose claimed_area overlaps the candidate's area, else
# empty. This is the beads read — durable ledger state, no agent messaging.
overlapping_held_claim() {  # candidate_area_json exclude_issue_id
  local cand="$1" exclude="$2" hnum harea shared
  while IFS='|' read -r hnum harea; do
    [[ -n "$hnum" ]] || continue
    shared="$(overlap_path "$cand" "$harea")" || continue
    printf '#%s (%s)' "$hnum" "$shared"; return 0
  done < <(db "SELECT i.number, COALESCE(l.claimed_area,'[]')
               FROM leases l JOIN issues i ON i.id=l.issue_id
               WHERE l.status='held' AND l.issue_id != $exclude;")
  return 1
}

# Atomic claim: lease + agent assignment + pending fix_attempt in ONE
# transaction. Returns non-zero if a unique index rejects the claim (raced) or
# anything else fails — leaving no half-claim (rolled back).
try_claim() {  # issue_id agent_id branch claimed_area_json
  sqlite3 -bail "$APIARY_DB" <<SQL 2>/dev/null
.timeout 10000
BEGIN IMMEDIATE;
INSERT INTO leases(issue_id, agent_id, acquired_at, expires_at, status, claimed_area)
  VALUES($1, $(sql_str "$2"), datetime('now'),
         datetime('now', '+$APIARY_LEASE_TTL seconds'), 'held', $(sql_str "$4"));
UPDATE agents SET state='working', current_issue=$1, last_heartbeat=datetime('now')
  WHERE agent_id=$(sql_str "$2") AND state='idle';
INSERT INTO fix_attempts(issue_id, agent_id, branch, outcome)
  VALUES($1, $(sql_str "$2"), $(sql_str "$3"), 'pending');
COMMIT;
SQL
}

main() {
  single_instance dispatch
  record_cycle dispatch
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
  AND i.state = 'open' AND i.quarantined = 0
  AND NOT EXISTS (SELECT 1 FROM leases l WHERE l.issue_id = i.id AND l.status='held')
ORDER BY d.low_confidence_review ASC, i.number ASC;
SQL
)"
  [[ -n "$candidates" ]] || { log "no fleet candidates available"; return; }

  local claimed=0 id number branch agent cand_area skips blocker
  while IFS='|' read -r id number; do
    [[ -n "$id" ]] || continue
    (( claimed >= free )) && break

    branch="$(branch_for "$number")"

    # Idempotency against the outside world: never open a second PR.
    if work_exists "$id" "$branch"; then
      record_existing "$id" "$branch" "${FOUND_PR_URL:-}"
      log "issue #$number: PR already exists (${FOUND_PR_URL:-prior pr_opened}); skipping"
      continue
    fi

    # --- stigmergy coordination: serialize overlapping work ---
    # Read the ledger fresh: if this issue's predicted area overlaps an in-flight
    # claim, defer it (don't run two agents on the same files at once). This is a
    # scheduling hint, never a gate. Anti-strand: after MAX_OVERLAP_SKIPS it runs
    # anyway so a wrong prediction can never permanently strand real work.
    cand_area="$(db "SELECT COALESCE(predicted_paths,'[]') FROM issues WHERE id=$id;")"
    skips="$(db "SELECT overlap_skips FROM issues WHERE id=$id;")"
    if (( skips < APIARY_MAX_OVERLAP_SKIPS )); then
      blocker="$(overlapping_held_claim "$cand_area" "$id" || true)"
      if [[ -n "$blocker" ]]; then
        db "UPDATE issues SET overlap_skips=overlap_skips+1,
            blocked_reason=$(sql_str "overlaps $blocker in-flight") WHERE id=$id;"
        emit_event deferred "" "$number" "overlaps $blocker"
        log "issue #$number DEFERRED: overlaps $blocker (skip $((skips+1))/$APIARY_MAX_OVERLAP_SKIPS)"
        continue
      fi
    else
      log "issue #$number overlap-skip limit ($skips) reached — claiming despite overlap (rebase-before-PR is the backstop)"
    fi

    # Grab a free agent slot (advisory; the per-agent unique index is final).
    agent="$(db "SELECT agent_id FROM agents WHERE state='idle' ORDER BY agent_id LIMIT 1;")"
    [[ -n "$agent" ]] || { log "no idle agent slot; stopping"; break; }

    if try_claim "$id" "$agent" "$branch" "$cand_area"; then
      claimed=$(( claimed + 1 ))
      # Claimed: clear the deferral state (fresh start; counter only accrues while
      # consecutively blocked).
      db "UPDATE issues SET overlap_skips=0, blocked_reason=NULL WHERE id=$id;"
      emit_event claimed "$agent" "$number" "branch $branch"
      log "issue #$number CLAIMED by $agent (branch $branch, area=$cand_area, lease TTL ${APIARY_LEASE_TTL}s)"
    else
      log "issue #$number claim lost to a race or failed; skipping"
    fi
  done <<< "$candidates"

  log "dispatch done: claimed=$claimed"
}

main "$@"
