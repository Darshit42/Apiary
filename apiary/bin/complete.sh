#!/usr/bin/env bash
# Apiary Core — clean completion. The agent runs this after the wrapper has
# allowed `gh pr create` and printed the PR URL. It records the attempt as
# pr_opened and releases the agent's own lease.
#
#   complete.sh <agent_id> <pr_url> [tokens_used] [cost_estimate]
#
# OWNERSHIP NOTE: the agent releases its OWN lease here because a clean
# pr_opened is the normal terminal path. The supervisor (Stage 7) owns the
# abnormal paths only: stale/expired leases, crashed/stuck agents. The two never
# both release the same lease — this path requires a still-'held' lease and a
# 'pending' attempt, both of which the supervisor's reclaim would have cleared.
set -euo pipefail
APIARY_COMPONENT="complete"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

agent_id="${1:-}"; pr_url="${2:-}"; tokens="${3:-0}"; cost="${4:-0}"
[[ -n "$agent_id" && -n "$pr_url" ]] || die "usage: complete.sh <agent_id> <pr_url> [tokens] [cost]"
[[ "$tokens" =~ ^[0-9]+$ ]] || tokens=0

issue_id="$(db "SELECT current_issue FROM agents WHERE agent_id=$(sql_str "$agent_id");")"
[[ -n "$issue_id" ]] || die "agent $agent_id has no current_issue"

sqlite3 -bail "$APIARY_DB" <<SQL
.timeout 10000
BEGIN IMMEDIATE;
UPDATE fix_attempts
   SET pr_url=$(sql_str "$pr_url"), outcome='pr_opened',
       tests_passed=1, tokens_used=$tokens, cost_estimate=$cost
 WHERE issue_id=$issue_id AND agent_id=$(sql_str "$agent_id") AND outcome='pending';
UPDATE leases SET status='released'
 WHERE issue_id=$issue_id AND agent_id=$(sql_str "$agent_id") AND status='held';
UPDATE agents SET state='idle', current_issue=NULL, tokens_since_last_pr=0
 WHERE agent_id=$(sql_str "$agent_id");
COMMIT;
SQL

emit_event pr_opened "$agent_id" \
  "$(db "SELECT number FROM issues WHERE id=$issue_id;")" "$pr_url"
log "issue id=$issue_id completed by $agent_id -> pr_opened ($pr_url); lease released"
