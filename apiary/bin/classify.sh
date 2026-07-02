#!/usr/bin/env bash
# Apiary Core — classifier (gates + model pass).
#
# Stage 3 (gates): pure code, ZERO model calls. For each eligible, open issue
# lacking an active decision (plus any with needs_reclassify=1) we run
# deterministic gates:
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

# ===========================================================================
# Stage 4 — the model classification pass. Operates ONLY on awaiting_model rows
# left by the gates. Exactly one claude call per issue (one retry on parse
# failure, then escalate). Never re-gates.
# ===========================================================================

# float helpers (awk; exit 0 == true)
flt_lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a<b)}'; }
flt_ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a>=b)}'; }

# Extract the JSON object from a model response: drop anything before the first
# '{' and after the last '}'. Handles stray prose / code fences without regex.
extract_json() {
  local s="$1"
  [[ "$s" == *'{'* && "$s" == *'}'* ]] || { printf '%s' ""; return 1; }
  s="{${s#*\{}"
  s="${s%\}*}}"
  printf '%s' "$s"
}

# One model call. Sets MODEL_TEXT / MODEL_IN / MODEL_OUT / MODEL_COST.
# Returns non-zero only on invocation failure (not on bad content).
call_classifier() {
  local prompt="$1" env
  MODEL_TEXT=""; MODEL_IN=0; MODEL_OUT=0; MODEL_COST=0
  if ! env="$("$APIARY_CLAUDE_BIN" -p "$prompt" --model "$APIARY_CLASSIFY_MODEL" \
                     --output-format json 2>/dev/null)"; then
    return 1
  fi
  # Claude Code's --output-format json wraps the reply; parse defensively and
  # fall back to treating the whole output as the reply if there's no envelope.
  MODEL_TEXT="$(jq -r '(.result // .text // empty)' <<<"$env" 2>/dev/null || true)"
  [[ -n "$MODEL_TEXT" ]] || MODEL_TEXT="$env"
  MODEL_IN="$(jq -r  '(.usage.input_tokens  // .input_tokens  // 0)' <<<"$env" 2>/dev/null || echo 0)"
  MODEL_OUT="$(jq -r '(.usage.output_tokens // .output_tokens // 0)' <<<"$env" 2>/dev/null || echo 0)"
  MODEL_COST="$(jq -r '(.total_cost_usd // .cost // 0)' <<<"$env" 2>/dev/null || echo 0)"
  [[ "$MODEL_IN"  =~ ^[0-9]+$ ]] || MODEL_IN=0
  [[ "$MODEL_OUT" =~ ^[0-9]+$ ]] || MODEL_OUT=0
  return 0
}

# Build the prompt for an issue by filling the template (literal replacement,
# no regex — safe for arbitrary issue text).
build_prompt() {
  local title="$1" body="$2" labels="$3" paths="$4" tmpl tax
  tmpl="$(cat "$APIARY_ROOT/prompts/classify.txt")"
  tax="$(printf '"%s", ' "${APIARY_TAXONOMY[@]}")"; tax="${tax%, }"
  tmpl="${tmpl//<<TAXONOMY>>/$tax}"
  tmpl="${tmpl//<<TITLE>>/$title}"
  tmpl="${tmpl//<<LABELS>>/$labels}"
  tmpl="${tmpl//<<PREDICTED_PATHS>>/$paths}"
  tmpl="${tmpl//<<BODY>>/$body}"
  printf '%s' "$tmpl"
}

# Record a model call in the cost ledger and bump the per-run counter.
record_cost() {   # issue_id input_tokens output_tokens cost
  local total=$(( $2 + $3 ))
  db "INSERT INTO cost(issue_id,phase,model,input_tokens,output_tokens,total_tokens,cost_estimate)
      VALUES($1,'classify',$(sql_str "$APIARY_CLASSIFY_MODEL"),$2,$3,$total,$4);"
  RUN_TOKENS=$(( RUN_TOKENS + total ))
}

# Finalize a decision row in place (atomic awaiting_model -> final).
finalize() {  # issue_id route category confidence inputs_json reasons_json lcr
  db <<SQL
UPDATE decisions SET
  route                 = $(sql_str "$2"),
  category              = $( [[ -n "$3" ]] && sql_str "$3" || echo NULL ),
  confidence            = $( [[ -n "$4" ]] && printf '%s' "$4" || echo NULL ),
  confidence_inputs     = $( [[ -n "$5" ]] && sql_str "$5" || echo NULL ),
  reasons               = $(sql_str "$6"),
  low_confidence_review = $7,
  status                = 'final',
  decided_at            = datetime('now')
WHERE issue_id = $1 AND status = 'awaiting_model' AND superseded = 0;
SQL
}

# Process one awaiting_model issue with the model.
model_classify_issue() {
  local id="$1" title body labels paths
  title="$( db "SELECT title FROM issues WHERE id=$id;")"
  body="$(  db "SELECT body  FROM issues WHERE id=$id;")"
  labels="$(db "SELECT COALESCE(labels,'[]')          FROM issues WHERE id=$id;")"
  paths="$( db "SELECT COALESCE(predicted_paths,'[]') FROM issues WHERE id=$id;")"

  local prompt; prompt="$(build_prompt "$title" "$body" "$labels" "$paths")"

  # One call, one retry on parse failure, then escalate.
  local attempt parsed="" obj=""
  for attempt in 1 2; do
    if ! call_classifier "$prompt"; then
      log "issue id=$id model invocation failed (attempt $attempt)"
      record_cost "$id" 0 0 0
      continue
    fi
    record_cost "$id" "$MODEL_IN" "$MODEL_OUT" "$MODEL_COST"
    obj="$(extract_json "$MODEL_TEXT" || true)"
    if [[ -n "$obj" ]] && printf '%s' "$obj" | jq -e 'has("category")' >/dev/null 2>&1; then
      parsed="$obj"; break
    fi
    log "issue id=$id parse failure (attempt $attempt)"
  done

  if [[ -z "$parsed" ]]; then
    finalize "$id" escalate "" "" "" \
      "$(jq -nc '["classifier_parse_failure: model returned no valid JSON"]')" 0
    log "issue id=$id -> escalate (classifier_parse_failure)"
    return
  fi

  # Pull + validate fields.
  local category mconf spec mreasons
  category="$(jq -r '.category // "uncategorized"' <<<"$parsed")"
  mconf="$(   jq -r '.confidence // 0'        <<<"$parsed")"
  spec="$(    jq -r '.spec_completeness // 0' <<<"$parsed")"
  mreasons="$(jq -c '(.reasons // [])'        <<<"$parsed" 2>/dev/null || echo '[]')"
  [[ "$mconf" =~ ^[0-9.]+$ ]] || mconf=0
  [[ "$spec"  =~ ^[0-9.]+$ ]] || spec=0

  # Valid category? (taxonomy member, or the special 'uncategorized')
  local in_tax=0 t
  for t in "${APIARY_TAXONOMY[@]}"; do [[ "$category" == "$t" ]] && in_tax=1; done
  if [[ "$category" != "uncategorized" && $in_tax -eq 0 ]]; then
    finalize "$id" escalate "$category" "" "" \
      "$(jq -nc --arg c "$category" '["classifier_parse_failure: invalid category \($c)"]')" 0
    log "issue id=$id -> escalate (invalid category '$category')"
    return
  fi

  # Confidence blend (acceptance NULL in MVP -> dropped from the weighted mean).
  local coverage blended inputs
  coverage="$APIARY_COVERAGE_DEFAULT"
  blended="$(awk -v m="$mconf" -v s="$spec" -v c="$coverage" \
    -v wm="$APIARY_BLEND_W_MODEL" -v ws="$APIARY_BLEND_W_SPEC" -v wc="$APIARY_BLEND_W_COVERAGE" \
    'BEGIN{den=wm+ws+wc; printf "%.4f", (den>0?(wm*m+ws*s+wc*c)/den:0)}')"
  inputs="$(jq -nc \
    --argjson m "$mconf" --argjson s "$spec" --argjson c "$coverage" --argjson b "$blended" \
    --argjson wm "$APIARY_BLEND_W_MODEL" --argjson ws "$APIARY_BLEND_W_SPEC" --argjson wc "$APIARY_BLEND_W_COVERAGE" \
    '{calibrated_model_confidence:$m, raw_model_confidence:$m, category_acceptance_rate:null,
      coverage_score:$c, spec_completeness:$s, blended:$b,
      weights:{model:$wm, spec:$ws, coverage:$wc}}')"

  # uncategorized always escalates regardless of score.
  if [[ "$category" == "uncategorized" ]]; then
    finalize "$id" escalate "$category" "$blended" "$inputs" \
      "$(jq -nc --argjson r "$mreasons" '["uncategorized: does not fit taxonomy"] + $r')" 0
    log "issue id=$id -> escalate (uncategorized) blended=$blended"
    return
  fi

  # Routing bands.
  if flt_lt "$blended" "$APIARY_CONF_LOW"; then
    finalize "$id" escalate "$category" "$blended" "$inputs" \
      "$(jq -nc --arg b "$blended" --argjson r "$mreasons" '["low_confidence: blended \($b) < LOW"] + $r')" 0
    log "issue id=$id -> escalate (low_confidence) blended=$blended"
  elif flt_ge "$blended" "$APIARY_CONF_HIGH"; then
    finalize "$id" fleet "$category" "$blended" "$inputs" "$mreasons" 0
    log "issue id=$id -> fleet (high) blended=$blended category=$category"
  else
    finalize "$id" fleet "$category" "$blended" "$inputs" \
      "$(jq -nc --arg b "$blended" --argjson r "$mreasons" '["low_confidence_review: blended \($b) in middle band"] + $r')" 1
    log "issue id=$id -> fleet (middle, flagged) blended=$blended category=$category"
  fi
}

model_phase() {
  local ids
  ids="$(db "SELECT issue_id FROM decisions WHERE status='awaiting_model' AND superseded=0;")"
  [[ -n "$ids" ]] || { log "model pass: nothing awaiting_model"; return; }
  need "$APIARY_CLAUDE_BIN"
  log "model pass start (per-run token cap=$APIARY_TOKEN_CAP_PER_RUN)"
  local n=0 id
  for id in $ids; do
    if [[ $RUN_TOKENS -ge $APIARY_TOKEN_CAP_PER_RUN ]]; then
      log "per-run token cap reached ($RUN_TOKENS); leaving remaining issues at awaiting_model"
      break
    fi
    model_classify_issue "$id"
    n=$((n+1))
  done
  log "model pass done: classified=$n run_tokens=$RUN_TOKENS"
}

RUN_TOKENS=0

main() {
  single_instance classify
  record_cycle classify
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
  log "gates phase done: processed=$n"

  # Stage 4: the single model call per survivor, then route.
  model_phase
}

main "$@"
