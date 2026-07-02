# Engine ↔ Backend interface (read-only)

The product backend reads engine state **only** through this interface. It must
**not** import or query the engine's SQLite schema directly. This is the seam that
keeps the three systems decoupled (no shared database).

## Transport

A read-only HTTP/JSON server published by the engine:

```sh
apiary export        # serves on $APIARY_EXPORT_ADDR (default 127.0.0.1:8787)
```

- The server opens SQLite in **read-only mode** (`file:<db>?mode=ro`); it can never
  mutate engine state.
- Bound to localhost; no CORS (the backend calls it server-side, never the browser).
- `contract_version` is returned by `/v1/health` and bumped on breaking changes; the
  backend pins it.

## Endpoints

All `GET`, all read-only. Collections wrap rows with a `generated_at` timestamp.

| Path             | Returns |
|------------------|---------|
| `/v1/health`     | `{status, db, contract_version, cycles:{scan,classify,dispatch,launch,supervisor -> last_run_at}, generated_at}` |
| `/v1/events`     | `{generated_at, events:[{ts, kind, agent_id, issue_number, detail}]}` — health/lifecycle timeline (newest first) |
| `/v1/rate`       | `{generated_at, samples:[{ts, remaining, limit, reset_at}]}` — GitHub rate-limit over time |
| `/v1/fleet`      | `{generated_at, agents:[{agent_id, state, current_issue, last_heartbeat, tokens_since_last_pr, nudges}]}` |
| `/v1/queue`      | `{generated_at, issues:[{number, title, state, url, quarantined, quarantine_reason, route, decision_status, low_confidence_review, category, confidence}]}` |
| `/v1/decisions`  | `{generated_at, decisions:[{issue_number, gates_passed, tripped_gates[], category, confidence, confidence_inputs{}, route, status, reasons[], low_confidence_review, classifier_version, prompt_version, superseded, decided_at}]}` |
| `/v1/attempts`   | `{generated_at, attempts:[{issue_number, agent_id, branch, pr_url, tests_passed, tokens_used, cost_estimate, hit_token_cap, outcome, created_at}]}` |
| `/v1/cost`       | `{generated_at, classify:{calls, tokens, usd}, by_phase:[…], by_issue:[…], series:[{ts, phase, tokens, usd}]}` (series = time-ordered rows for cumulative cost) |

JSON columns (`tripped_gates`, `confidence_inputs`, `reasons`) are parsed into real
JSON, not returned as strings.

## What the backend does with this

The backend's `EngineClient` fetches these documents and re-exposes them through the
**product** API (its own OpenAPI contract), adding product concerns (workspace
scoping, auth seams) that do not exist here. Product metrics (zero-touch rate,
cost-per-resolved, false-positive rate) are **computed in the backend** from
`/v1/decisions` + `/v1/attempts` — the engine interface stays raw.

## Not in scope here

No writes. Approve/reject/reprompt write-back is a separate, later, hardened path —
it will not live on this read-only interface.
