// The panel against a stand-in worker: `orca plugin test` runs this in Node with the real runtime.
import { assert, mockHost, mount, test } from 'orca/testing'
import type { MapView } from '../src/protocol'
import * as panel from '../src/panel'
import { inferred, known, row, STATES, unknown, view } from './fixtures/panel-views'

function open(v: MapView, extra: Record<string, unknown> = {}, requests: Record<string, unknown> = {}) {
  const host = mockHost({
    requests: { 'view.lease': { ok: true }, view: v, ...requests } as never,
    results: extra
  })
  return { host, mounted: mount(panel, { host }) }
}

const STATE_WORDS = ['waiting', 'working', 'blocked', 'in review', 'done', 'abandoned', 'unknown']

test('rendersRowsWithStateWords', async () => {
  const { mounted } = open(view())
  const p = await mounted
  for (const word of STATE_WORDS) {
    assert.ok(p.find({ type: 'Badge', text: new RegExp(word) }), `state word "${word}" is shown`)
  }
  assert.ok(p.find({ text: /demo-repo/ }))
  assert.ok(p.find({ text: /newest/ }))
  assert.ok(p.find({ text: /1\/7 done/ }))
  assert.equal(STATES.length, STATE_WORDS.length)
  assert.deepEqual(p.errors, [])
  await p.unmount()
})

test('tildeOnInferred', async () => {
  const v = view({
    rows: [row(1, 'working', { stateInferred: true, tier: inferred('risky'), rung: inferred(2), model: inferred('opus'), tokens: inferred({ in: 10, out: 20 }) })]
  })
  const p = await open(v).mounted
  assert.ok(p.find({ text: /~working/ }), 'inferred state')
  assert.ok(p.find({ text: /~risky/ }))
  assert.ok(p.find({ text: /~2/ }))
  assert.ok(p.find({ text: /~opus/ }))
  assert.ok(p.find({ text: /~10/ }))
  await p.unmount()
})

test('dashOnUnknown', async () => {
  const v = view({
    rows: [row(1, 'unknown', { tier: unknown, rung: unknown, mode: unknown, model: unknown, tokens: unknown, prUnknown: true })]
  })
  const p = await open(v).mounted
  for (const label of ['tier', 'rung', 'mode', 'model', 'tokens']) {
    assert.ok(p.find({ text: new RegExp(`${label} —`) }), `${label} shows a dash`)
  }
  assert.ok(p.find({ text: /PR —/ }))
  assert.ok(p.find({ type: 'Badge', text: /\?/ }), 'unknown state shows ?')
  // A missing direction is a dash, never 0.
  const half = view({ rows: [row(1, 'working', { tokens: known({ in: 5, out: null }) })] })
  const q = await open(half).mounted
  assert.ok(q.find({ text: /5 in \/ — out/ }))
  await p.unmount()
  await q.unmount()
})

test('offStatusMessage', async () => {
  const p = await open(view({ status: 'off', rows: [], plans: [], plan: null })).mounted
  assert.ok(p.find({ text: /crew64-map is off for this repository/ }))
  await p.unmount()
})

test('noPlanMessage', async () => {
  const p = await open(view({ status: 'no-plan', rows: [], plans: [], plan: null })).mounted
  assert.ok(p.find({ text: /No plan in progress\./ }))
  await p.unmount()
})

test('ambiguousShowsRepoPicker', async () => {
  const picked: string[] = []
  const v = view({ status: 'ambiguous', rows: [], plan: null, plans: [], candidates: [{ id: 'a', name: 'alpha' }, { id: 'b', name: 'beta' }] })
  const chosen = view({ repo: { name: 'beta', host: null } })
  const { mounted } = open(v, {}, { selectRepo: ({ id }: { id: string }) => (picked.push(id), chosen) })
  const p = await mounted
  const select = p.find({ type: 'Select', label: /repository/i })
  assert.ok(select)
  assert.deepEqual((select.props.options as { value: string }[]).map((o) => o.value), ['a', 'b'])
  await p.select({ type: 'Select', label: /repository/i }, 'b')
  assert.deepEqual(picked, ['b'])
  assert.ok(p.find({ text: /beta/ }))
  await p.unmount()
})

test('planPickerListsPlansNewestFirst', async () => {
  const picked: string[] = []
  const { mounted } = open(view(), {}, { selectPlan: ({ plan }: { plan: string }) => (picked.push(plan), view({ plan })) })
  const p = await mounted
  const select = p.find({ type: 'Select', label: /plan/i })
  assert.ok(select)
  assert.deepEqual(
    (select.props.options as { value: string }[]).map((o) => o.value),
    ['docs/plans/newest.md', 'docs/plans/middle.md', 'docs/plans/older.md']
  )
  await p.select({ type: 'Select', label: /plan/i }, 'docs/plans/older.md')
  assert.deepEqual(picked, ['docs/plans/older.md'])
  await p.unmount()
})

test('worktreeLinkCallsWorkspaceOpen', async () => {
  const v = view({ rows: [row(1, 'working', { worktreePath: '/w/t1', branch: 'sky64/t1' })] })
  const { host, mounted } = open(v, {}, { 'workspace.open': ({ path }: { path: string }) => ({ opened: path === '/w/t1' }) })
  const p = await mounted
  assert.ok(p.find({ text: /sky64\/t1/ }), 'branch name shown')
  await p.press({ text: 'worktree' })
  assert.deepEqual(host.calls.filter((c) => (c.params as { name?: string }).name === 'workspace.open'), [
    { method: 'plugin.request', params: { name: 'workspace.open', input: { path: '/w/t1' } } }
  ])
  assert.deepEqual(p.refusals, [])
  await p.unmount()
})

test('prLinkCallsOpenExternal', async () => {
  const v = view({ rows: [row(1, 'review', { pr: { number: 12, url: 'https://github.com/o/r/pull/12', state: 'open' } })] })
  const { host, mounted } = open(v, { 'shell.openExternal': { opened: true } })
  const p = await mounted
  await p.press({ text: /PR #12/ })
  assert.deepEqual(host.callsOf('shell.openExternal'), [{ url: 'https://github.com/o/r/pull/12' }])
  await p.unmount()
})

test('noWriteCalls', async () => {
  const v = view({ rows: [row(1, 'working', { worktreePath: '/w/t1', pr: { number: 3, url: 'https://github.com/o/r/pull/3', state: 'open' } })] })
  const { host, mounted } = open(v, { 'shell.openExternal': { opened: true } }, { 'workspace.open': { opened: true } })
  const p = await mounted
  await p.press({ text: 'worktree' })
  await p.press({ text: /PR #3/ })
  await p.post('view', view())
  const allowed = /^(workspace\.open|shell\.openExternal|plugin\.request|storage\.)/
  const stray = host.calls.map((c) => c.method).filter((m) => !allowed.test(m))
  assert.deepEqual(stray, [])
  await p.unmount()
})

test('viewEventReplacesTheShownMap', async () => {
  const p = await open(view({ rows: [row(1, 'working')] })).mounted
  assert.ok(p.find({ text: /Task 1 title/ }))
  await p.post('view', view({ rows: [row(2, 'done', { title: 'Another' })] }))
  assert.ok(p.find({ text: /Another/ }))
  assert.equal(p.find({ text: /Task 1 title/ }), null)
  await p.unmount()
})

test('leaseRenewsEvery30sAndStopsOnUnmount', async () => {
  const g = globalThis as unknown as {
    setInterval: (fn: () => void, ms?: number) => unknown
    clearInterval: (id: unknown) => void
  }
  const realSet = g.setInterval
  const realClear = g.clearInterval
  const timers: { fn: () => void; ms: number | undefined; cleared: boolean }[] = []
  g.setInterval = (fn, ms) => {
    const t = { fn, ms, cleared: false }
    timers.push(t)
    return t
  }
  g.clearInterval = (id) => {
    const t = timers.find((x) => x === id)
    if (t) t.cleared = true
  }
  try {
    let leases = 0
    const host = mockHost({ requests: { 'view.lease': () => (leases++, { ok: true as const }), view: view() } as never })
    const p = await mount(panel, { host })
    assert.equal(leases, 1, 'leases at once')
    const lease = timers.find((t) => t.ms === 30_000)
    assert.ok(lease, 'a 30 s timer runs while mounted')
    lease.fn()
    await p.settled()
    assert.equal(leases, 2, 'renews on each tick')
    await p.unmount()
    assert.equal(lease.cleared, true, 'timer stops on unmount')
  } finally {
    g.setInterval = realSet
    g.clearInterval = realClear
  }
})

test('workerFailureIsShownNotSwallowed', async () => {
  const { mounted } = open(view(), {}, { view: () => { throw new Error('worker down') } })
  const p = await mounted
  assert.ok(p.find({ text: /worker down/ }))
  await p.unmount()
})
