// No build step: Orca strips the types and compiles the JSX when the panel loads.
// Show only: the panel never stops, dispatches, approves or edits. It opens links and switches
// which plan or repository it views, nothing else.
import {
  atom,
  Badge,
  Callout,
  EmptyState,
  Heading,
  Link,
  plugin,
  read,
  Row,
  Select,
  Separator,
  set,
  shell,
  Skeleton,
  Stack,
  Text,
  type PanelContext,
  type Tone
} from 'orca'
import type { Cell, MapView, TaskRow, TaskState } from './protocol'

/** Renew the worker's visibility lease well inside its 90 s window. */
const LEASE_RENEW_MS = 30_000
const DASH = '—'

/** What the worker last sent; null until it answers. */
const current = atom<MapView | null>(null)
/** The last failed request, shown instead of a silent blank. */
const failure = atom<string | null>(null)

const STATE_LOOK: Record<TaskState, { word: string; tone: Tone }> = {
  waiting: { word: 'waiting', tone: 'neutral' },
  working: { word: 'working', tone: 'accent' },
  blocked: { word: 'blocked', tone: 'danger' },
  review: { word: 'in review', tone: 'warning' },
  done: { word: 'done', tone: 'success' },
  abandoned: { word: 'abandoned', tone: 'neutral' },
  unknown: { word: '? unknown', tone: 'neutral' }
}

const message = (error: unknown): string => (error instanceof Error ? error.message : String(error))

function show(next: MapView): void {
  set(current, next)
  set(failure, null)
}

async function ask(call: () => Promise<MapView>): Promise<void> {
  try {
    show(await call())
  } catch (error) {
    set(failure, message(error))
  }
}

/** Runs once before the first render; what it pushes to `subscriptions` ends with the panel. */
export function setup(ctx: PanelContext): void {
  const lease = (): void => {
    plugin.request('view.lease').catch((error) => set(failure, message(error)))
  }
  lease()
  const timer = setInterval(lease, LEASE_RENEW_MS)
  ctx.subscriptions.push({ dispose: () => clearInterval(timer) })
  ctx.subscriptions.push(plugin.on('view', show))
  void ask(() => plugin.request('view'))
}

const cell = <T,>(c: Cell<T>, text: (v: T) => string = String): string =>
  c.value === null ? DASH : `${c.inferred ? '~' : ''}${text(c.value)}`

const count = (n: number | null, mark = ''): string => (n === null ? DASH : `${mark}${n}`)

function tokens(c: TaskRow['tokens']): string {
  if (c.value === null) return DASH
  const mark = c.inferred ? '~' : ''
  return `${count(c.value.in, mark)} in / ${count(c.value.out, mark)} out`
}

/** Combining long stroke: the one strikethrough plain text can carry. */
const struck = (text: string): string => [...text].map((ch) => `${ch}̶`).join('')

const base = (plan: string): string => plan.split('/').pop()?.replace(/\.md$/, '') ?? plan

async function openWorktree(path: string): Promise<void> {
  try {
    const { opened } = await plugin.request('workspace.open', { path })
    if (!opened) throw new Error(`Orca has no workspace for ${path}`)
  } catch (error) {
    set(failure, message(error))
  }
}

async function openUrl(url: string): Promise<void> {
  try {
    await shell.openExternal(url)
  } catch (error) {
    set(failure, message(error))
  }
}

function Links({ row }: { row: TaskRow }) {
  const pr = row.pr
  return (
    <Row gap="sm" wrap>
      {row.worktreePath ? <Link onPress={() => openWorktree(row.worktreePath as string)}>worktree</Link> : <Text muted size="xs">worktree {DASH}</Text>}
      <Text muted size="xs">{row.branch ?? DASH}</Text>
      {pr ? (
        <Link onPress={() => openUrl(pr.url)}>{`PR #${pr.number} (${pr.state})`}</Link>
      ) : (
        <Text muted size="xs">{row.prUnknown ? `PR ${DASH}` : 'no PR'}</Text>
      )}
    </Row>
  )
}

function TaskCard({ row, abandoned }: { row: TaskRow; abandoned: boolean }) {
  const look = STATE_LOOK[row.state]
  const title = `#${row.task} ${abandoned ? struck(row.title) : row.title}`
  return (
    <Stack gap="xs">
      <Row justify="between" align="center">
        <Text weight="semibold" muted={abandoned}>{title}</Text>
        <Badge tone={look.tone}>{`${row.stateInferred ? '~' : ''}${look.word}`}</Badge>
      </Row>
      {row.state === 'waiting' && row.waitingOn.length > 0 ? (
        <Text muted size="xs">{`waiting on ${row.waitingOn.map((n) => `#${n}`).join(', ')}`}</Text>
      ) : null}
      {row.stateNote ? <Text muted size="xs">{row.stateNote}</Text> : null}
      <Text muted size="xs">{`tier ${cell(row.tier)} · rung ${cell(row.rung)} · mode ${cell(row.mode)}`}</Text>
      <Text muted size="xs">{`model ${cell(row.model)}`}</Text>
      <Text muted size="xs">
        {`reviews ${row.reviews.used}/${row.reviews.allowance} · escalations ${row.escalations} · tokens ${tokens(row.tokens)}`}
      </Text>
      <Links row={row} />
    </Stack>
  )
}

function Notes({ notes }: { notes: string[] }) {
  return notes.length === 0 ? null : (
    <Stack gap="none">
      {notes.map((note, i) => <Text key={i} muted size="xs">{note}</Text>)}
    </Stack>
  )
}

function RepoPicker({ view }: { view: MapView }) {
  return (
    <Stack gap="sm">
      <Callout tone="warning" title="More than one repository is open">
        Choose the repository this panel shows.
      </Callout>
      <Select
        label="Repository"
        placeholder="Choose a repository"
        options={view.candidates.map((c) => ({ value: c.id, label: c.name }))}
        onChange={(id) => ask(() => plugin.request('selectRepo', { id }))}
      />
      <Notes notes={view.notes} />
    </Stack>
  )
}

function PlanPicker({ view }: { view: MapView }) {
  // ISO timestamps sort as text; the worker's order is not relied on.
  const plans = [...view.plans].sort((a, b) => (a.lastTs < b.lastTs ? 1 : a.lastTs > b.lastTs ? -1 : 0))
  if (plans.length < 2) return null
  return (
    <Select
      label="Plan"
      labelHidden
      value={view.plan ?? undefined}
      options={plans.map((p) => ({ value: p.plan, label: base(p.plan) }))}
      onChange={(plan) => ask(() => plugin.request('selectPlan', { plan }))}
    />
  )
}

function Totals({ view }: { view: MapView }) {
  const t = view.totals
  return (
    <Stack gap="xs">
      <Text weight="semibold">Totals</Text>
      <Text size="xs">{`tokens ${t.tokensIn} in / ${t.tokensOut} out`}</Text>
      <Text size="xs">{`escalations ${t.escalations} · review cycles ${t.reviewsUsed}/${t.reviewsAllowance}`}</Text>
    </Stack>
  )
}

function Plan({ view }: { view: MapView }) {
  return (
    <Stack gap="sm">
      <Stack gap="xs">
        <Row justify="between" align="center">
          <Heading level={2}>{view.repo?.name ?? DASH}</Heading>
          <Badge tone="neutral">{`${view.totals.done}/${view.totals.total} done`}</Badge>
        </Row>
        <Text muted size="xs">{view.plan ? base(view.plan) : DASH}</Text>
        <PlanPicker view={view} />
      </Stack>
      <Separator />
      {view.rows.map((row) => (
        <Stack key={row.task} gap="sm">
          <TaskCard row={row} abandoned={row.state === 'abandoned'} />
          <Separator />
        </Stack>
      ))}
      <Totals view={view} />
      <Notes notes={view.notes} />
    </Stack>
  )
}

function Body({ view }: { view: MapView }) {
  switch (view.status) {
    case 'ambiguous':
      return <RepoPicker view={view} />
    case 'off':
      return (
        <Stack gap="sm">
          <EmptyState title="crew64-map is off for this repository" description="Turn on features.build_map in .claude/crew64.json to record a map." />
          <Notes notes={view.notes} />
        </Stack>
      )
    case 'no-plan':
      return (
        <Stack gap="sm">
          <EmptyState title="No plan in progress." />
          <Notes notes={view.notes} />
        </Stack>
      )
    case 'error':
      return (
        <Stack gap="sm">
          <Callout tone="danger" title="crew64-map could not read this repository" />
          <Notes notes={view.notes} />
        </Stack>
      )
    default:
      return <Plan view={view} />
  }
}

export default function Panel() {
  const view = read(current)
  const problem = read(failure)
  return (
    <Stack gap="md">
      {problem ? <Callout tone="danger" title="Request failed">{problem}</Callout> : null}
      {view ? <Body view={view} /> : problem ? null : <Skeleton lines={4} label="Loading the map" />}
    </Stack>
  )
}
