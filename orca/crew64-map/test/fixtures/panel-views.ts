// MapView fixtures shared by test/panel.test.ts and src/panel.check.ts.
import type { MapView, TaskRow, TaskState } from '../../src/protocol'

const known = <T>(value: T) => ({ value, inferred: false })
const inferred = <T>(value: T) => ({ value, inferred: true })
const unknown = { value: null, inferred: false }

export function row(task: number, state: TaskState, patch: Partial<TaskRow> = {}): TaskRow {
  return {
    task,
    title: `Task ${task} title`,
    state,
    stateInferred: false,
    stateNote: null,
    waitingOn: [],
    tier: known('normal'),
    rung: known(1),
    mode: known('delegated'),
    model: known('claude-sonnet-5-5'),
    reviews: { used: 1, allowance: 2 },
    escalations: 0,
    tokens: known({ in: 1200, out: 340 }),
    worktreePath: null,
    branch: null,
    pr: null,
    prUnknown: false,
    ...patch
  }
}

export const STATES: TaskState[] = ['waiting', 'working', 'blocked', 'review', 'done', 'abandoned', 'unknown']

export function view(patch: Partial<MapView> = {}): MapView {
  return {
    status: 'ok',
    repo: { name: 'demo-repo', host: null },
    candidates: [],
    plans: [
      { plan: 'docs/plans/older.md', lastTs: '2026-11-20T10:00:00Z' },
      { plan: 'docs/plans/newest.md', lastTs: '2026-11-25T10:00:00Z' },
      { plan: 'docs/plans/middle.md', lastTs: '2026-11-22T10:00:00Z' }
    ],
    plan: 'docs/plans/newest.md',
    rows: STATES.map((state, i) => row(i + 1, state)),
    totals: { done: 1, total: 7, tokensIn: 8400, tokensOut: 2380, escalations: 2, reviewsUsed: 7, reviewsAllowance: 14 },
    notes: [],
    ...patch
  }
}

export { inferred, known, unknown }
