-- Agent guardrails: configurable spend/usage limits for agents.
--
-- A guardrail caps how much work an agent (or every agent in a workspace) may
-- start within a rolling period. Limits are expressed in tokens and task
-- counts — the two quantities the backend tracks as ground truth (task_usage +
-- agent_task_queue). Dollar cost is deliberately NOT used for enforcement:
-- model pricing lives client-side (see runtime.go) precisely so price changes
-- never require a back-fill, and blocking an agent on a possibly-stale
-- hardcoded price would be fragile. The settings UI surfaces an *estimated*
-- cost on top of these token figures; the server enforces tokens/tasks only.
--
-- Scope resolution at enqueue time:
--   * a row with agent_id set    -> caps that one agent's usage
--   * the row with agent_id NULL -> workspace default, caps the workspace-wide
--                                   aggregate across all agents
-- The agent-specific row wins when both exist.
CREATE TABLE agent_guardrail (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    workspace_id UUID NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
    -- NULL = the workspace-wide default guardrail.
    agent_id UUID REFERENCES agent(id) ON DELETE CASCADE,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,

    -- Limits. NULL on any dimension means "no limit on that dimension".
    -- Token limits sum input + output + cache_read + cache_write.
    daily_token_limit   BIGINT CHECK (daily_token_limit   IS NULL OR daily_token_limit   >= 0),
    monthly_token_limit BIGINT CHECK (monthly_token_limit IS NULL OR monthly_token_limit >= 0),
    daily_task_limit    INT    CHECK (daily_task_limit     IS NULL OR daily_task_limit    >= 0),
    monthly_task_limit  INT    CHECK (monthly_task_limit   IS NULL OR monthly_task_limit  >= 0),

    -- Behaviour when a hard limit is reached.
    --   block -> new tasks are refused at enqueue time
    --   warn  -> tasks still run, but an alert is raised
    action TEXT NOT NULL DEFAULT 'block' CHECK (action IN ('block', 'warn')),

    -- Raise a warning alert once usage crosses this percentage of any limit,
    -- before the hard limit is hit.
    warn_threshold_pct INT NOT NULL DEFAULT 80
        CHECK (warn_threshold_pct BETWEEN 1 AND 100),

    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Exactly one workspace-default row (agent_id IS NULL) per workspace. A plain
-- UNIQUE(workspace_id, agent_id) would not enforce this because SQL treats
-- NULLs as distinct, so every default insert would succeed.
CREATE UNIQUE INDEX uniq_agent_guardrail_ws_default
    ON agent_guardrail (workspace_id)
    WHERE agent_id IS NULL;

-- One guardrail per (workspace, agent).
CREATE UNIQUE INDEX uniq_agent_guardrail_agent
    ON agent_guardrail (workspace_id, agent_id)
    WHERE agent_id IS NOT NULL;

CREATE INDEX idx_agent_guardrail_workspace ON agent_guardrail (workspace_id);

-- Idempotency ledger for guardrail alerts. The enforcement path raises an
-- alert at most once per (guardrail, kind, metric, period) so a busy agent
-- enqueuing many tasks in a day doesn't spam the inbox / Slack with the same
-- "80% of daily token budget" notice. The UNIQUE constraint is the dedup key:
-- the writer does INSERT ... ON CONFLICT DO NOTHING RETURNING id and only
-- fires the alert when a row was actually created.
CREATE TABLE agent_guardrail_alert (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    guardrail_id UUID NOT NULL REFERENCES agent_guardrail(id) ON DELETE CASCADE,
    workspace_id UUID NOT NULL REFERENCES workspace(id) ON DELETE CASCADE,
    agent_id UUID REFERENCES agent(id) ON DELETE CASCADE,
    -- 'warn' (crossed warn_threshold_pct) or 'block' (hit the hard limit).
    kind TEXT NOT NULL CHECK (kind IN ('warn', 'block')),
    -- which limit tripped: daily_tokens | monthly_tokens | daily_tasks | monthly_tasks
    metric TEXT NOT NULL,
    -- period bucket: 'YYYY-MM-DD' for daily metrics, 'YYYY-MM' for monthly.
    period_key TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (guardrail_id, kind, metric, period_key)
);

CREATE INDEX idx_agent_guardrail_alert_workspace ON agent_guardrail_alert (workspace_id);
