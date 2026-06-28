-- Guardrail CRUD ------------------------------------------------------------

-- name: ListGuardrails :many
SELECT * FROM agent_guardrail
WHERE workspace_id = $1
ORDER BY agent_id NULLS FIRST;

-- name: GetGuardrail :one
SELECT * FROM agent_guardrail
WHERE id = $1 AND workspace_id = $2;

-- name: GetWorkspaceDefaultGuardrail :one
SELECT * FROM agent_guardrail
WHERE workspace_id = $1 AND agent_id IS NULL;

-- name: GetAgentGuardrail :one
SELECT * FROM agent_guardrail
WHERE workspace_id = $1 AND agent_id = $2;

-- name: UpsertWorkspaceGuardrail :one
-- Workspace-default guardrail (agent_id NULL). ON CONFLICT infers the partial
-- unique index uniq_agent_guardrail_ws_default via its predicate.
INSERT INTO agent_guardrail (
    workspace_id, agent_id, enabled,
    daily_token_limit, monthly_token_limit, daily_task_limit, monthly_task_limit,
    action, warn_threshold_pct
) VALUES (
    $1, NULL, $2,
    sqlc.narg('daily_token_limit'), sqlc.narg('monthly_token_limit'),
    sqlc.narg('daily_task_limit'), sqlc.narg('monthly_task_limit'),
    $3, $4
)
ON CONFLICT (workspace_id) WHERE agent_id IS NULL
DO UPDATE SET
    enabled             = EXCLUDED.enabled,
    daily_token_limit   = EXCLUDED.daily_token_limit,
    monthly_token_limit = EXCLUDED.monthly_token_limit,
    daily_task_limit    = EXCLUDED.daily_task_limit,
    monthly_task_limit  = EXCLUDED.monthly_task_limit,
    action              = EXCLUDED.action,
    warn_threshold_pct  = EXCLUDED.warn_threshold_pct,
    updated_at          = now()
RETURNING *;

-- name: UpsertAgentGuardrail :one
-- Per-agent guardrail. ON CONFLICT infers uniq_agent_guardrail_agent.
INSERT INTO agent_guardrail (
    workspace_id, agent_id, enabled,
    daily_token_limit, monthly_token_limit, daily_task_limit, monthly_task_limit,
    action, warn_threshold_pct
) VALUES (
    $1, $2, $3,
    sqlc.narg('daily_token_limit'), sqlc.narg('monthly_token_limit'),
    sqlc.narg('daily_task_limit'), sqlc.narg('monthly_task_limit'),
    $4, $5
)
ON CONFLICT (workspace_id, agent_id) WHERE agent_id IS NOT NULL
DO UPDATE SET
    enabled             = EXCLUDED.enabled,
    daily_token_limit   = EXCLUDED.daily_token_limit,
    monthly_token_limit = EXCLUDED.monthly_token_limit,
    daily_task_limit    = EXCLUDED.daily_task_limit,
    monthly_task_limit  = EXCLUDED.monthly_task_limit,
    action              = EXCLUDED.action,
    warn_threshold_pct  = EXCLUDED.warn_threshold_pct,
    updated_at          = now()
RETURNING *;

-- name: DeleteGuardrail :one
DELETE FROM agent_guardrail
WHERE id = $1 AND workspace_id = $2
RETURNING id;

-- Period usage (enforcement + analytics) -------------------------------------
-- Token total sums every billable dimension (input + output + cache read +
-- cache write). Task count is the number of agent_task_queue rows created in
-- the window, regardless of terminal status — a run that started counts even
-- if it later failed, which is the intuitive "how many runs did this agent
-- kick off" figure.

-- name: GetAgentUsageSince :one
SELECT
    COALESCE((
        SELECT SUM(tu.input_tokens + tu.output_tokens + tu.cache_read_tokens + tu.cache_write_tokens)
        FROM task_usage tu
        JOIN agent_task_queue atq ON atq.id = tu.task_id
        WHERE atq.agent_id = $1 AND tu.created_at >= @since::timestamptz
    ), 0)::bigint AS total_tokens,
    COALESCE((
        SELECT COUNT(*)
        FROM agent_task_queue atq
        WHERE atq.agent_id = $1 AND atq.created_at >= @since::timestamptz
    ), 0)::bigint AS task_count;

-- name: GetWorkspaceUsageSince :one
SELECT
    COALESCE((
        SELECT SUM(tu.input_tokens + tu.output_tokens + tu.cache_read_tokens + tu.cache_write_tokens)
        FROM task_usage tu
        JOIN agent_task_queue atq ON atq.id = tu.task_id
        JOIN agent a ON a.id = atq.agent_id
        WHERE a.workspace_id = $1 AND tu.created_at >= @since::timestamptz
    ), 0)::bigint AS total_tokens,
    COALESCE((
        SELECT COUNT(*)
        FROM agent_task_queue atq
        JOIN agent a ON a.id = atq.agent_id
        WHERE a.workspace_id = $1 AND atq.created_at >= @since::timestamptz
    ), 0)::bigint AS task_count;

-- Alert idempotency ----------------------------------------------------------

-- name: TryInsertGuardrailAlert :one
-- Returns the new row only when this (guardrail, kind, metric, period) alert
-- has not fired before. ON CONFLICT DO NOTHING + RETURNING yields zero rows on
-- a duplicate, which the caller reads as pgx.ErrNoRows and skips re-alerting.
INSERT INTO agent_guardrail_alert (
    guardrail_id, workspace_id, agent_id, kind, metric, period_key
) VALUES ($1, $2, $3, $4, $5, $6)
ON CONFLICT (guardrail_id, kind, metric, period_key) DO NOTHING
RETURNING *;
