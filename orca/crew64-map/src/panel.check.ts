// `orca plugin check` renders the panel once per scenario. The real worker reads the ledger, git
// and GitHub of whatever is on disk, so each scenario answers the panel's `view` request
// itself with a fixed MapView instead; the worker's own behaviour is covered by test/main.test.ts.
import { defineCheck } from 'orca/testing'
import { view } from '../test/fixtures/panel-views'
import type { MapView } from './protocol'

const answering = (mapView: MapView) => ({
  requests: { 'view.lease': { ok: true as const }, view: mapView }
})

const empty = { rows: [], plans: [], plan: null }

export default defineCheck({
  ok: answering(view()),
  off: answering(view({ status: 'off', ...empty })),
  noPlan: answering(view({ status: 'no-plan', ...empty })),
  ambiguous: answering(view({ status: 'ambiguous', ...empty, candidates: [{ id: 'a', name: 'alpha' }, { id: 'b', name: 'beta' }] })),
  error: answering(view({ status: 'error', ...empty, notes: ['ledger unreadable'] }))
})
