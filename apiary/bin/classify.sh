#!/usr/bin/env bash
# Apiary Core — classifier, HARD GATES ONLY (Stage 3).
#
# Pure code. ZERO model calls — the model pass is Stage 4. For each eligible,
# open issue lacking an active decision (plus any with needs_reclassify=1) we
# run deterministic gates:
#
#   * Gates are ABSOLUTE VETOES, not weights. We evaluate ALL of them and
#     collect every tripped reason (no short-circuit) so the decision log holds
#     the full picture. Any trip => route=escalate, NO model call.
#   * Survivors get an interim decision row with status='awaiting_model' and
#     route=NULL, so Stage 4 can find them and "route is set" stays equivalent
#     to "decision is final".
#
# Idempotency / supersede: we only select issues with no active (superseded=0)
# decision, OR needs_reclassify=1. On reclassify we mark prior active decisions
# superseded=1 and APPEND a fresh row (append-only audit trail preserved), then
# clear needs_reclassify. Re-running with no content change writes nothing new.

set -euo pipefail
APIARY_COMPONENT="classify"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

need jq
need sqlite3

# --- gate evaluation --------------------------------------------------------
# Globals filled per-issue, then read by run_gates.
TRIPPED_JSON=()   # array of compact {gate,detail} json objects

trip() {   # trip <gate> <detail>
  TRIPPED_JSON+=( "$(jq -nc --arg g "$1" --arg d "$2" '{gate:$g, detail:$d}')" )
}

gate_protected_path() {
  local paths_json="$1" p
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    if path_is_protected "$p"; then
      trip protected_path "predicted path '$p' matches a protected glob"
    fi
  done < <(printf '%s' "$paths_json" | jq -r '.[]? // empty')
}

gate_no_verifiability() {
  # MVP: if there is no test command, a fix cannot be proven safe.
  if [[ -z "${APIARY_TEST_CMD// /}" ]]; then
    trip no_verifiability "no test command configured (APIARY_TEST_CMD empty)"
  fi
}

gate_ambiguity() {
  local body="$1" paths_json="$2" len signal=0
  len=${#body}
  if [[ $len -lt $APIARY_MIN_BODY_LEN ]]; then
    trip ambiguity "body too short ($len < $APIARY_MIN_BODY_LEN chars)"
    return
  fi
  # actionable signal: keyword regex, OR a backticked token, OR known paths.
  if printf '%s' "$body" | grep -qiE "$APIARY_AMBIGUITY_SIGNALS"; then signal=1; fi
  if printf '%s' "$body" | grep -q '`'; then signal=1; fi
  if [[ "$(printf '%s' "$paths_json" | jq 'length')" -gt 0 ]]; then signal=1; fi
  if [[ $signal -eq 0 ]]; then
    trip ambiguity "no actionable signal (no expected/actual, target, or path)"
  fi
}

gate_cross_cutting() {
  local title="$1" body="$2" labels_json="$3" hay marker
  hay="$(printf '%s\n%s' "$title" "$body" | tr '[:upper:]' '[:lower:]')"
  for marker in "${APIARY_CROSSCUT_MARKERS[@]}"; do
    # word-ish boundary match, case-insensitive (hay already lowercased).
    if printf '%s' "$hay" | grep -qE "(^|[^a-z])${marker}([^a-z]|$)"; then
      trip cross_cutting "matches cross-cutting marker '$marker'"
    fi
  done
  if printf '%s' "$labels_json" | jq -e --arg l "$APIARY_CROSSCUT_LABEL" \
       'any(.[]?; . == $l)' >/dev/null 2>&1; then
    trip cross_cutting "carries label '$APIARY_CROSSCUT_LABEL'"
  fi
}

run_gates() {   # run_gates <title> <body> <labels_json> <paths_json>
  TRIPPED_JSON=()
  gate_protected_path "$4"
  gate_no_verifiability
  gate_ambiguity "$2" "$4"
  gate_cross_cutting "$1" "$2" "$3"
}

# --- per-issue processing ---------------------------------------------------

classify_issue() {
  local id="$1" title body labels paths state eligible
  title="$(  db "SELECT title FROM issues WHERE id=$id;")"
  body="$(   db "SELECT body  FROM issues WHERE id=$id;")"
  labels="$( db "SELECT COALESCE(labels,'[]')          FROM issues WHERE id=$id;")"
  paths="$(  db "SELECT COALESCE(predicted_paths,'[]') FROM issues WHERE id=$id;")"
  state="$(  db "SELECT state    FROM issues WHERE id=$id;")"
  eligible="$(db "SELECT eligible FROM issues WHERE id=$id;")"

  # Safety net: never classify a closed or ineligible issue (assert).
  if [[ "$state" != "open" || "$eligible" != "1" ]]; then
    log "skip issue id=$id (state=$state eligible=$eligible) — should have been filtered"
    return
  fi

  run_gates "$title" "$body" "$labels" "$paths"

  # Supersede any prior active decision (reclassify path). No-op normally.
  db "UPDATE decisions SET superseded=1 WHERE issue_id=$id AND superseded=0;"

  local tripped_arr reasons_arr cv pv
  cv="$(sql_str "$APIARY_CLASSIFIER_VERSION")"
  pv="$(sql_str "$APIARY_PROMPT_VERSION")"

  if [[ ${#TRIPPED_JSON[@]} -gt 0 ]]; then
    tripped_arr="$(printf '%s\n' "${TRIPPED_JSON[@]}" | jq -cs '.')"
    reasons_arr="$(printf '%s' "$tripped_arr" | jq -c '[.[] | "\(.gate): \(.detail)"]')"
    db <<SQL
INSERT INTO decisions
  (issue_id, gates_passed, tripped_gates, category, confidence, confidence_inputs,
   route, status, reasons, superseded, classifier_version, prompt_version, decided_at)
VALUES
  ($id, 0, $(sql_str "$tripped_arr"), NULL, NULL, NULL,
   'escalate', 'final', $(sql_str "$reasons_arr"), 0, $cv, $pv, datetime('now'));
SQL
    log "issue id=$id GATED -> escalate ($(printf '%s' "$tripped_arr" | jq -r '[.[].gate] | join(",")'))"
  else
    db <<SQL
INSERT INTO decisions
  (issue_id, gates_passed, tripped_gates, category, confidence, confidence_inputs,
   route, status, reasons, superseded, classifier_version, prompt_version, decided_at)
VALUES
  ($id, 1, '[]', NULL, NULL, NULL,
   NULL, 'awaiting_model', NULL, 0, $cv, $pv, datetime('now'));
SQL
    log "issue id=$id PASSED gates -> awaiting_model"
  fi

  # Clear the reclassify flag now that a fresh decision exists.
  db "UPDATE issues SET needs_reclassify=0 WHERE id=$id;"
}

main() {
  log "classify (gates only) start"
  local ids
  ids="$(db <<'SQL'
SELECT i.id FROM issues i
WHERE i.state = 'open' AND i.eligible = 1
  AND ( NOT EXISTS (SELECT 1 FROM decisions d
                    WHERE d.issue_id = i.id AND d.superseded = 0)
        OR i.needs_reclassify = 1 );
SQL
)"
  local n=0 id
  for id in $ids; do
    classify_issue "$id"
    n=$((n+1))
  done
  log "classify (gates only) done: processed=$n"
}

main "$@"
