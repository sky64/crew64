# 0015. Opus orchestration and the shared Claude window

On 2026-12-14 the owner selected Opus 5.5 as the main model. The 18:00 Eastern
window ran out at roughly 20:42. Local Claude logs showed about 397k Fable and
331k Opus output tokens across concurrent sessions. Token counts alone cannot
assign a percentage of subscription usage to each model. This is an owner-directed
trial with no post-change outcome data yet.

Use Sonnet 5.5 for routine planning and Opus 5.5 when scope is ambiguous, risk is
high or architecture needs design. Keep the implementation ladder, escalation
allowance, approval rules and independent reviews. Fable remains a manual choice.

The local Claude user settings run a copy of tools/hooks/crew64-budget.py.
It reads Orca's local default Claude session series in trusted crew64 checkouts.
Run `python3 -I ~/.claude/hooks/crew64-budget.py status` for a current reading.
Use the same command with `history` in place of `status` to compare observed windows.
At 60% limit Opus concurrency, at 75% defer large batches, at 85% checkpoint
and finish reviews, and at 95% reserve capacity for recovery. These are advisory
instructions. Missing readings, readings older than 20 minutes and expired windows
give no automatic restriction. Never skip a required review to save capacity.

Recovery records live in ~/.local/state/crew64/checkpoints/<session-id>.jsonl.
They point to the transcript, checkout, branch, HEAD and tracked changes at task
events and stops. Inspect current git status, untracked files, Orca Runs and pending
side effects against the transcript before resuming. A record does not prove success.
Compare elapsed time to the 75% and 95% thresholds and completed tasks over
several similar windows before deciding on further model changes.

## Restoring this machine setup

Copy `tools/hooks/crew64-budget.py` to `~/.claude/hooks/crew64-budget.py`.
Merge [the Claude settings example](../templates/claude-budget-settings.json)
into `~/.claude/settings.json`. Preserve unrelated settings and hooks, appending
each example entry once to its event array. The example is for Claude user
settings. In `~/.config/crew64/crew64.json`, set `models.orchestrator` to
`claude-opus-5-5` when using a machine template. Explicit launch flags and
resumed chats may still select a different model.
