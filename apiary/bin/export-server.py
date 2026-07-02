#!/usr/bin/env python3
"""Apiary engine — read-only JSON export server (the engine<->backend interface).

This is the ONLY supported way for another system (the product backend) to read
engine state. It opens the engine's SQLite database in READ-ONLY mode and serves
small JSON documents over localhost. Consumers must treat these JSON shapes as the
contract and must NOT import or query the SQLite schema directly.

Run via `apiary export` (see bin/apiary). Config:
  APIARY_DB            path to the engine SQLite database
  APIARY_EXPORT_ADDR   bind address, default 127.0.0.1:8787

Endpoints (all GET, all read-only):
  /v1/health     liveness + db reachability + schema/contract version
  /v1/fleet      agent slots: state, heartbeat, current issue, tokens, nudges
  /v1/queue      issues with their active decision route/status + quarantine
  /v1/decisions  the decision log (gates, category, confidence, inputs, route)
  /v1/attempts   fix attempts (branch, PR url, outcome, tokens/cost)
  /v1/cost       cost ledger summary + rows

Design notes:
  * Read-only: the connection uses mode=ro; the server can never mutate state.
  * No CORS: the backend calls this server-side, not the browser. Keep it bound
    to localhost.
  * JSON columns (tripped_gates, confidence_inputs, reasons, labels,
    predicted_paths) are parsed into real JSON, not returned as strings.
"""
from __future__ import annotations

import json
import os
import sqlite3
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Bump when the JSON contract changes in a breaking way; the backend pins this.
# v2 adds the health/lifecycle timeline (/v1/events), cycle freshness (health.cycles),
# and rate-limit samples (/v1/rate) — all additive.
CONTRACT_VERSION = "2"


def _db_path() -> str:
    db = os.environ.get("APIARY_DB")
    if not db:
        raise SystemExit("export-server: APIARY_DB is not set")
    return db


def _connect(db: str) -> sqlite3.Connection:
    # Read-only URI connection: physically cannot write to the engine DB.
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    con.row_factory = sqlite3.Row
    return con


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


def _json_or_none(s):
    if s is None:
        return None
    try:
        return json.loads(s)
    except (ValueError, TypeError):
        return s  # tolerate non-JSON; surface the raw string rather than crash


def _rows(con: sqlite3.Connection, sql: str, params=()) -> list[dict]:
    return [dict(r) for r in con.execute(sql, params).fetchall()]


# --- endpoint builders ------------------------------------------------------

def health(con) -> dict:
    ok = con.execute("SELECT 1").fetchone() is not None
    # Cycle freshness: last run time per periodic component ("are timers firing?").
    cycles = {r["component"]: r["last_run_at"]
              for r in _rows(con, "SELECT component, last_run_at FROM job_runs")}
    return {"status": "ok" if ok else "degraded", "db": ok,
            "contract_version": CONTRACT_VERSION, "cycles": cycles,
            "generated_at": _now()}


def events(con) -> dict:
    rows = _rows(con, """
        SELECT ts, kind, agent_id, issue_number, detail
        FROM events ORDER BY id DESC LIMIT 1000
    """)
    return {"generated_at": _now(), "events": rows}


def rate(con) -> dict:
    rows = _rows(con, """
        SELECT ts, remaining, limit_total AS "limit", reset_at
        FROM rate_samples ORDER BY id DESC LIMIT 1000
    """)
    return {"generated_at": _now(), "samples": rows}


def fleet(con) -> dict:
    agents = _rows(con, """
        SELECT agent_id, state, current_issue, last_heartbeat,
               tokens_since_last_pr, nudges
        FROM agents ORDER BY agent_id
    """)
    return {"generated_at": _now(), "agents": agents}


def queue(con) -> dict:
    issues = _rows(con, """
        SELECT i.number, i.title, i.state, i.url, i.quarantined,
               i.quarantine_reason, i.blocked_reason, i.overlap_skips,
               d.route, d.status AS decision_status,
               d.low_confidence_review, d.category, d.confidence
        FROM issues i
        LEFT JOIN decisions d ON d.issue_id = i.id AND d.superseded = 0
        ORDER BY i.number
    """)
    return {"generated_at": _now(), "issues": issues}


def decisions(con) -> dict:
    rows = _rows(con, """
        SELECT i.number AS issue_number, d.gates_passed, d.tripped_gates,
               d.category, d.confidence, d.confidence_inputs, d.route, d.status,
               d.reasons, d.low_confidence_review, d.classifier_version,
               d.prompt_version, d.superseded, d.decided_at
        FROM decisions d JOIN issues i ON i.id = d.issue_id
        ORDER BY d.id DESC
    """)
    for r in rows:
        r["tripped_gates"] = _json_or_none(r["tripped_gates"])
        r["confidence_inputs"] = _json_or_none(r["confidence_inputs"])
        r["reasons"] = _json_or_none(r["reasons"])
    return {"generated_at": _now(), "decisions": rows}


def attempts(con) -> dict:
    rows = _rows(con, """
        SELECT i.number AS issue_number, f.agent_id, f.branch, f.pr_url,
               f.tests_passed, f.tokens_used, f.cost_estimate, f.hit_token_cap,
               f.outcome, f.created_at
        FROM fix_attempts f JOIN issues i ON i.id = f.issue_id
        ORDER BY f.id DESC
    """)
    return {"generated_at": _now(), "attempts": rows}


def cost(con) -> dict:
    summary = con.execute("""
        SELECT COUNT(*) AS calls, COALESCE(SUM(total_tokens),0) AS tokens,
               COALESCE(SUM(cost_estimate),0) AS usd
        FROM cost WHERE phase = 'classify'
    """).fetchone()
    by_phase = _rows(con, """
        SELECT phase, COUNT(*) AS calls, COALESCE(SUM(total_tokens),0) AS tokens,
               COALESCE(SUM(cost_estimate),0) AS usd
        FROM cost GROUP BY phase
    """)
    # Per-issue/per-phase breakdown so a consumer can attribute spend by route
    # (e.g. fleet-only classify cost). Additive to the contract.
    by_issue = _rows(con, """
        SELECT i.number AS issue_number, c.phase,
               COALESCE(SUM(c.total_tokens),0) AS tokens,
               COALESCE(SUM(c.cost_estimate),0) AS usd
        FROM cost c JOIN issues i ON i.id = c.issue_id
        GROUP BY i.number, c.phase
    """)
    # Time-ordered rows so a consumer can build a cumulative cost/tokens line.
    recent = _rows(con, """
        SELECT created_at AS ts, phase, total_tokens AS tokens, cost_estimate AS usd
        FROM cost ORDER BY id ASC
    """)
    return {"generated_at": _now(),
            "classify": {"calls": summary["calls"], "tokens": summary["tokens"],
                         "usd": summary["usd"]},
            "by_phase": by_phase, "by_issue": by_issue, "series": recent}


ROUTES = {
    "/v1/health": health,
    "/v1/fleet": fleet,
    "/v1/queue": queue,
    "/v1/decisions": decisions,
    "/v1/attempts": attempts,
    "/v1/cost": cost,
    "/v1/events": events,
    "/v1/rate": rate,
}


class Handler(BaseHTTPRequestHandler):
    server_version = "apiary-export/1"

    def _send(self, code: int, payload: dict):
        body = json.dumps(payload, default=str).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):  # noqa: N802 (stdlib naming)
        path = self.path.split("?", 1)[0].rstrip("/") or "/v1/health"
        builder = ROUTES.get(path)
        if builder is None:
            self._send(404, {"error": "not_found", "path": path,
                             "routes": sorted(ROUTES)})
            return
        try:
            con = _connect(_db_path())
            try:
                self._send(200, builder(con))
            finally:
                con.close()
        except Exception as exc:  # never crash the server on a bad read
            self._send(500, {"error": "internal", "detail": str(exc)})

    def log_message(self, fmt, *args):  # quieter logging to stderr
        pass


def main():
    addr = os.environ.get("APIARY_EXPORT_ADDR", "127.0.0.1:8787")
    host, _, port = addr.partition(":")
    httpd = ThreadingHTTPServer((host, int(port or "8787")), Handler)
    print(f"apiary export: read-only JSON on http://{addr} "
          f"(contract v{CONTRACT_VERSION}, db={_db_path()})")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        httpd.shutdown()


if __name__ == "__main__":
    main()
