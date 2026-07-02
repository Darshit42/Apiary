-- Apiary Core — database schema
-- One SQLite database holds all engine state. The deterministic layer writes
-- here; agents read from here. Safe to run repeatedly (idempotent).

PRAGMA journal_mode = WAL;        -- crash-safe concurrent reads/writes
PRAGMA foreign_keys = ON;

-- ---------------------------------------------------------------------------
-- issues: every open issue the scanner has seen. Zero-LLM-cost population.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS issues (
    id              INTEGER PRIMARY KEY AUTOINCREMENT,
    repo            TEXT    NOT NULL,            -- owner/name
    number          INTEGER NOT NULL,            -- GitHub issue number
    title           TEXT    NOT NULL,
    body            TEXT,
    labels          TEXT,                        -- json array
    state           TEXT    NOT NULL DEFAULT 'open',
    url             TEXT,                         -- html url of the issue
    predicted_paths TEXT,                        -- json array, best-effort globs
    content_hash    TEXT,                         -- sha of title+body
    eligible        INTEGER NOT NULL DEFAULT 1,   -- 0 if carrying a skip label
    needs_reclassify INTEGER NOT NULL DEFAULT 0,  -- content changed after a decision
    quarantined     INTEGER NOT NULL DEFAULT 0,   -- supervisor: needs-human, out of fleet
    quarantine_reason TEXT,                        -- why (e.g. blocked command, token cap)
    -- Coordination (beads): scheduling state when an issue is deferred because its
    -- predicted area overlaps an in-flight claim. blocked_reason is human-readable;
    -- overlap_skips is the anti-strand/livelock counter (see APIARY_MAX_OVERLAP_SKIPS).
    blocked_reason  TEXT,
    overlap_skips   INTEGER NOT NULL DEFAULT 0,
    scanned_at      TEXT    NOT NULL DEFAULT (datetime('now')),
    UNIQUE(repo, number)
);
CREATE INDEX IF NOT EXISTS idx_issues_repo_number ON issues(repo, number);
CREATE INDEX IF NOT EXISTS idx_issues_state       ON issues(state);

-- ---------------------------------------------------------------------------
-- decisions: the DECISION LOG. Append-only, sacred, written from issue #1.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS decisions (
    id                 INTEGER PRIMARY KEY AUTOINCREMENT,
    issue_id           INTEGER NOT NULL REFERENCES issues(id),
    gates_passed       INTEGER NOT NULL,         -- 0/1
    tripped_gates      TEXT,                     -- json array of gate names
    category           TEXT,                     -- null when gated before model call
    confidence         REAL,                     -- blended confidence, null if gated
    confidence_inputs  TEXT,                     -- json {model_conf, spec, coverage}
    route              TEXT,                      -- fleet | escalate; NULL until final
    status             TEXT    NOT NULL DEFAULT 'final',
                       -- final         : route is set, decision is terminal
                       -- awaiting_model: survived gates, Stage 4 still owes a route
    reasons            TEXT,                     -- json array (human readable)
    low_confidence_review INTEGER NOT NULL DEFAULT 0, -- 1 = fleet but flag for human
    superseded         INTEGER NOT NULL DEFAULT 0, -- 1 when replaced after reclassify
    classifier_version TEXT,
    prompt_version     TEXT,
    shareable_prior    TEXT,                     -- reserved; cross-client deferred
    decided_at         TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS idx_decisions_issue  ON decisions(issue_id);
CREATE INDEX IF NOT EXISTS idx_decisions_route  ON decisions(route);
CREATE INDEX IF NOT EXISTS idx_decisions_status ON decisions(status);
CREATE INDEX IF NOT EXISTS idx_decisions_active ON decisions(issue_id, superseded);

-- ---------------------------------------------------------------------------
-- leases: atomic ownership of an issue by an agent. A partial UNIQUE index
-- guarantees at most one HELD lease per issue (the atomicity guard).
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS leases (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    issue_id    INTEGER NOT NULL REFERENCES issues(id),
    agent_id    TEXT    NOT NULL,
    acquired_at TEXT    NOT NULL DEFAULT (datetime('now')),
    expires_at  TEXT    NOT NULL,
    status      TEXT    NOT NULL DEFAULT 'held', -- held | expired | released
    -- Stigmergy coordination (beads): the predicted files this claim will touch,
    -- copied from the issue's predicted_paths AT CLAIM TIME. ADVISORY scheduling
    -- hint only (predicted_paths is not ground truth) — never a gate. The
    -- gh-wrapper's protected-path check on the ACTUAL diff remains authoritative.
    claimed_area TEXT                            -- json array of paths/globs
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_leases_one_held
    ON leases(issue_id) WHERE status = 'held';
-- An agent may hold at most one lease at a time. Lets SQLite (not bash) reject
-- a racing dispatcher that tries to assign the same agent slot twice.
CREATE UNIQUE INDEX IF NOT EXISTS idx_leases_one_per_agent
    ON leases(agent_id) WHERE status = 'held';
CREATE INDEX IF NOT EXISTS idx_leases_agent ON leases(agent_id);

-- ---------------------------------------------------------------------------
-- fix_attempts: one row per agent attempt at an issue.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS fix_attempts (
    id             INTEGER PRIMARY KEY AUTOINCREMENT,
    issue_id       INTEGER NOT NULL REFERENCES issues(id),
    agent_id       TEXT    NOT NULL,
    branch         TEXT,
    pr_url         TEXT,
    tests_passed   INTEGER,                      -- 0/1/null
    tokens_used    INTEGER NOT NULL DEFAULT 0,
    cost_estimate  REAL    NOT NULL DEFAULT 0,
    hit_token_cap  INTEGER NOT NULL DEFAULT 0,   -- 0/1
    outcome        TEXT    NOT NULL DEFAULT 'pending',
                   -- pending|pr_opened|merged|rejected|reprompted|took_by_hand
    created_at     TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS idx_fix_attempts_issue ON fix_attempts(issue_id);
CREATE INDEX IF NOT EXISTS idx_fix_attempts_agent ON fix_attempts(agent_id);

-- ---------------------------------------------------------------------------
-- agents: live state of each agent slot.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS agents (
    agent_id              TEXT PRIMARY KEY,
    tmux_session          TEXT,
    worktree              TEXT,
    state                 TEXT NOT NULL DEFAULT 'idle', -- idle|working|stuck|dead
    current_issue         INTEGER REFERENCES issues(id),
    last_heartbeat        TEXT,
    tokens_since_last_pr  INTEGER NOT NULL DEFAULT 0,
    last_commit           INTEGER NOT NULL DEFAULT 0,   -- commit count snapshot (progress)
    last_progress_at      TEXT,                         -- when real progress last seen
    nudges                INTEGER NOT NULL DEFAULT 0     -- escalation-ladder rung counter
);
CREATE INDEX IF NOT EXISTS idx_agents_state ON agents(state);

-- ---------------------------------------------------------------------------
-- cost: token / cost ledger. One row per model call (classify or fix). The
-- per-run cap is enforced live in code; this is the durable audit of spend.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS cost (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    issue_id      INTEGER REFERENCES issues(id),
    phase         TEXT    NOT NULL,              -- classify | fix
    model         TEXT,
    input_tokens  INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    total_tokens  INTEGER NOT NULL DEFAULT 0,
    cost_estimate REAL    NOT NULL DEFAULT 0,
    created_at    TEXT    NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS idx_cost_issue ON cost(issue_id);
CREATE INDEX IF NOT EXISTS idx_cost_phase ON cost(phase);

-- ---------------------------------------------------------------------------
-- events: append-only health/lifecycle TIMELINE. The supervisor ladder + reaper
-- + agent spawn already have these moments; this persists them durably (they were
-- only logged to journald before) so an unattended run can be judged after the
-- fact. This is the timeline behind the dashboard's activity feed + uptime.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS events (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    ts            TEXT    NOT NULL DEFAULT (datetime('now')),
    kind          TEXT    NOT NULL,   -- agent_spawned|healthy|stuck|nudged|kicked|
                                      -- reclaimed|quarantined|token_cap_kill|pr_opened|
                                      -- fail_to_start|session_reaped|poll_reaped|
                                      -- lease_extended|deferred|blocked_permission
    agent_id      TEXT,
    issue_number  INTEGER,
    detail        TEXT
);
CREATE INDEX IF NOT EXISTS idx_events_ts   ON events(ts);
CREATE INDEX IF NOT EXISTS idx_events_kind ON events(kind);

-- job_runs: last cycle timestamp per periodic component. Powers the "are the
-- timers firing?" liveness signal (a stale newest-cycle == the loop stalled).
CREATE TABLE IF NOT EXISTS job_runs (
    component    TEXT PRIMARY KEY,    -- scan|classify|dispatch|launch|supervisor
    last_run_at  TEXT NOT NULL,
    runs         INTEGER NOT NULL DEFAULT 0
);

-- rate_samples: periodic GitHub rate-limit readings (the /rate_limit endpoint is
-- free) so a leaked-poll drain shows as a falling line vs. a flat healthy one.
CREATE TABLE IF NOT EXISTS rate_samples (
    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    ts          TEXT NOT NULL DEFAULT (datetime('now')),
    remaining   INTEGER,
    limit_total INTEGER,
    reset_at    TEXT
);
CREATE INDEX IF NOT EXISTS idx_rate_ts ON rate_samples(ts);
