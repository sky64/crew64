// Where the worker reads from: the crew64 ledger, git, `gh` and the `orca` CLI, all on the host
// the worker runs on (decision 0013: transport same-host, so there is no RemoteSource).
// Security: every subprocess is execFile with an argument array (never a shell string) and a 10 s
// timeout. Paths come only from workspace.list, Orca's own listings or the ledger, and the cwd of a
// call is one of them; nothing from the log is spliced into a command line unvalidated; tokens are
// never read or logged.
import { execFile } from 'node:child_process'
import { homedir } from 'node:os'
import { basename, dirname, isAbsolute, join, resolve } from 'node:path'
import { lstat, readdir, readFile, realpath, stat } from 'node:fs/promises'
import type { LedgerShow, Live } from './protocol'

const TIMEOUT_MS = 10_000
const MAX_BUFFER = 8 * 1024 * 1024
const GH_INTERVAL_MS = 60_000
const PAGE_SIZE = 100
const MAX_PAGES = 10
const LIST_LIMIT = 500
const LIST_LIMIT_MAX = 5000
const PLANS_DIR = 'docs/superpowers/plans'

export type ExecFn = (cmd: string, args: string[], opts: { cwd?: string }) => Promise<string>
export type FsLike = {
  readdir(path: string): Promise<string[]>
  readFile(path: string): Promise<string>
  exists(path: string): Promise<boolean>
  realpath(path: string): Promise<string>
  isSymlink(path: string): Promise<boolean>
}
export type SourceSettings = { orcaCli?: string; crew64Root?: string }

export interface Source {
  ledger(repoRoot: string): Promise<LedgerShow | null>
  /** `branches` lets the source read `Tokens:` commit trailers for tasks the log has no tokens for. */
  live(repoRoot: string, taskPaths: string[], branches?: { task: number; branch: string }[]): Promise<Live>
  /** The plan's Markdown: the repo-relative `plan` when given, else the newest plan file. */
  planFile(repoRoot: string, plan?: string): Promise<string | null>
  /** The main checkout of the repository a workspace path belongs to. */
  repoRoot(workspacePath: string): Promise<string | null>
  /** The repository's log directory, for the file watch. */
  logDir(repoRoot: string): Promise<string | null>
  /** Why something is unavailable, each reason once. */
  notes(): string[]
}

/** The real execFile: argument array, no shell, 10 s timeout. */
export const realExec: ExecFn = (cmd, args, opts) =>
  new Promise((done, fail) => {
    execFile(cmd, args, { cwd: opts.cwd, timeout: TIMEOUT_MS, maxBuffer: MAX_BUFFER, encoding: 'utf8', windowsHide: true },
      (error, stdout) => (error ? fail(error) : done(stdout)))
  })

export const realFs: FsLike = {
  readdir,
  readFile: (p) => readFile(p, 'utf8'),
  exists: (p) => stat(p).then(() => true, () => false),
  realpath,
  isSymlink: (p) => lstat(p).then((s) => s.isSymbolicLink())
}

export type LocalSourceConfig = {
  exec: ExecFn
  fs: FsLike
  home: string
  env: Record<string, string | undefined>
  now: () => number
  settings: () => Promise<SourceSettings>
}

export function realConfig(settings: () => Promise<SourceSettings>): LocalSourceConfig {
  const env = process.env
  return { exec: realExec, fs: realFs, home: env.HOME || homedir(), env, now: () => Date.now(), settings }
}

const compareVersions = (a: string, b: string): number => {
  const pa = a.split('.').map((x) => parseInt(x, 10) || 0)
  const pb = b.split('.').map((x) => parseInt(x, 10) || 0)
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    const d = (pa[i] ?? 0) - (pb[i] ?? 0)
    if (d !== 0) return d
  }
  return 0
}

/** Letters, digits and `._/-`, not starting with `-`: safe as a git revision argument. */
const SAFE_REF = /^[A-Za-z0-9_][A-Za-z0-9._/-]*$/
const asRecord = (v: unknown): Record<string, unknown> => (typeof v === 'object' && v !== null ? (v as Record<string, unknown>) : {})
const asList = (v: unknown): Record<string, unknown>[] => (Array.isArray(v) ? v.map(asRecord) : [])
const num = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null)
const str = (v: unknown): string | null => (typeof v === 'string' && v !== '' ? v : null)

type PrCache = { at: number; prs: Live['prs'] }

/** Worker stages after which the agent has ended, whatever its session's liveness says. */
const FINISHED_STAGES = new Set(['succeeded', 'failed', 'cancelled', 'canceled', 'abandoned', 'released'])
/** Orca attention categories that mean the worker waits on the owner. Orca also sets requiresAction for
 *  failure, interruption, unverifiable and stale (orchestration-fleet-attention.js); those are not "blocked". */
const WAITING_CATEGORIES = new Set(['input', 'approval', 'guidance'])
const UNVERIFIED_CATEGORIES = new Set(['unverifiable', 'stale'])

export type WorkerRecord = {
  dispatchId: string | null
  taskId: string | null
  /** The worker's worktree path (the part of the workspace id after `::`). */
  path: string | null
  /** structworker_* for a structured chat worker, term_* for a terminal agent. */
  handle: string | null
  /** Orca's liveness verdict is live and the worker has not finished. */
  live: boolean
  finished: boolean
  /** Orca's worker stage (running, succeeded, failed, ...), null when not given. */
  stage: string | null
  /** The worker waits on the owner: an input, approval or guidance request. */
  requiresAction: boolean
  /** Orca cannot verify the worker's status (unverifiable or stale). */
  unverified: boolean
  /** When Orca observed the worker, ms since epoch. */
  observedAt: number | null
}

/** One `orchestration worker-list --full` row; concise rows (no projection) read as not live. */
export function workerRecord(w: Record<string, unknown>): WorkerRecord {
  const p = asRecord(w.projection)
  const workspace = str(asRecord(p.workspace).id) ?? str(asRecord(w.resource).worktreeId)
  const at = workspace === null ? -1 : workspace.indexOf('::')
  const stage = str(asRecord(p.stage).worker) ?? str(w.workerState)
  const finished = stage !== null && FINISHED_STAGES.has(stage)
  const raw = asRecord(p.attention).categories
  const categories = Array.isArray(raw) ? raw.filter((c): c is string => typeof c === 'string') : []
  return {
    dispatchId: str(w.dispatchId),
    taskId: str(w.taskId),
    path: workspace !== null && at >= 0 ? workspace.slice(at + 2) : null,
    handle: str(w.agentTerminalHandle) ?? str(asRecord(w.resource).terminalHandle),
    live: str(asRecord(p.liveness).verdict) === 'live' && !finished,
    finished,
    stage,
    requiresAction: categories.some((c) => WAITING_CATEGORIES.has(c)),
    unverified: categories.some((c) => UNVERIFIED_CATEGORIES.has(c)),
    observedAt: num(asRecord(p.liveness).observedAt) ?? num(asRecord(p.evidence).lastObservedAt)
  }
}

export class LocalSource implements Source {
  private readonly noteSet = new Set<string>()
  private readonly prCache = new Map<string, PrCache>()
  private readonly prInflight = new Map<string, Promise<Live['prs']>>()
  private readonly baseCache = new Map<string, string>()

  constructor(private readonly cfg: LocalSourceConfig) {}

  notes(): string[] {
    return [...this.noteSet]
  }

  private note(text: string): void {
    this.noteSet.add(text)
  }

  async ledger(repoRoot: string): Promise<LedgerShow | null> {
    const script = await this.ledgerScript()
    if (script === null) return null
    try {
      const out = await this.cfg.exec('python3', ['-I', script, 'show', '--json'], { cwd: repoRoot })
      return JSON.parse(out) as LedgerShow
    } catch {
      this.note('the crew64 ledger could not be read (crew64_ledger.py show failed)')
      return null
    }
  }

  async logDir(repoRoot: string): Promise<string | null> {
    const script = await this.ledgerScript()
    if (script === null) return null
    try {
      const dir = (await this.cfg.exec('python3', ['-I', script, 'path'], { cwd: repoRoot })).trim()
      return dir !== '' && isAbsolute(dir) ? dir : null
    } catch {
      return null
    }
  }

  async repoRoot(workspacePath: string): Promise<string | null> {
    try {
      const out = (await this.cfg.exec('git', ['rev-parse', '--git-common-dir'], { cwd: workspacePath })).trim()
      const common = isAbsolute(out) ? out : resolve(workspacePath, out)
      return basename(common) === '.git' ? dirname(common) : null
    } catch {
      return null
    }
  }

  /**
   * Reads a plan only through real files: no symlink component below the repository, and the real
   * path of the file inside the real path of the plans directory, inside the real repository.
   */
  async planFile(repoRoot: string, plan?: string): Promise<string | null> {
    const dir = join(repoRoot, PLANS_DIR)
    try {
      if (!(await this.plainPath(repoRoot, PLANS_DIR.split('/')))) return null
      let names: string[]
      if (plan !== undefined) {
        const target = resolve(repoRoot, plan)
        if (!target.startsWith(resolve(dir) + '/') || !target.endsWith('.md')) return null
        names = [target.slice(resolve(dir).length + 1)]
      } else {
        names = (await this.cfg.fs.readdir(dir)).filter((f) => f.endsWith('.md')).sort().reverse()
      }
      for (const name of names) {
        const text = await this.readPlan(repoRoot, dir, name)
        if (text !== null) return text
      }
      return null
    } catch {
      return null
    }
  }

  /** True when every component of `parts` below `base` exists as a real directory or file, not a symlink. */
  private async plainPath(base: string, parts: string[]): Promise<boolean> {
    let at = base
    for (const part of parts) {
      at = join(at, part)
      if (await this.cfg.fs.isSymlink(at)) return false
    }
    return true
  }

  private async readPlan(repoRoot: string, dir: string, name: string): Promise<string | null> {
    if (!(await this.plainPath(dir, name.split('/')))) return null
    const file = join(dir, name)
    const [realRepo, realDir, realFile] = await Promise.all([
      this.cfg.fs.realpath(repoRoot), this.cfg.fs.realpath(dir), this.cfg.fs.realpath(file)
    ])
    const inside = realDir.startsWith(realRepo + '/') && realFile.startsWith(realDir + '/')
    return inside ? this.cfg.fs.readFile(file) : null
  }

  async live(repoRoot: string, taskPaths: string[], branches: { task: number; branch: string }[] = []): Promise<Live> {
    const live: Live = { worktrees: [], terminals: [], needsInput: [], prs: null }
    await this.readOrca(repoRoot, taskPaths, live)
    live.prs = await this.pullRequests(repoRoot)
    const polled = this.prCache.get(repoRoot)?.at
    if (polled !== undefined) live.prsFetchedAt = polled
    const trailers = await this.trailerTokens(repoRoot, branches)
    if (Object.keys(trailers).length > 0) live.trailerTokens = trailers
    return live
  }

  // --- crew64 tools ---------------------------------------------------------------------

  private async ledgerScript(): Promise<string | null> {
    const root = await this.crew64Root()
    const script = root === null ? null : join(root, 'tools', 'crew64_ledger.py')
    if (script !== null && (await this.cfg.fs.exists(script))) return script
    this.note('crew64 tools not found: set the crew64 folder in the plugin settings or CREW64_ROOT')
    return null
  }

  private async crew64Root(): Promise<string | null> {
    const setting = str((await this.cfg.settings()).crew64Root)
    if (setting !== null) return setting
    const env = str(this.cfg.env.CREW64_ROOT)
    if (env !== null) return env
    const base = join(this.cfg.home, '.claude', 'plugins', 'cache', 'crew64', 'crew64')
    try {
      const versions = (await this.cfg.fs.readdir(base)).sort(compareVersions)
      const highest = versions.pop()
      return highest === undefined ? null : join(base, highest)
    } catch {
      return null
    }
  }

  // --- Orca CLI -------------------------------------------------------------------------

  private async orcaCli(): Promise<string | null> {
    const setting = str((await this.cfg.settings()).orcaCli)
    const config = str(this.cfg.env.XDG_CONFIG_HOME) ?? join(this.cfg.home, '.config')
    const path = setting ?? join(config, 'orca', 'linux-orca-cli-shim', 'orca')
    if (await this.cfg.fs.exists(path)) return path
    this.note('the orca CLI was not found, so live terminal state is unknown: set its path in the plugin settings')
    return null
  }

  /** Runs one Orca CLI listing and returns its rows with the paging facts, or null when the call fails. */
  private async orcaPage(cli: string, args: string[], key: string): Promise<{ rows: Record<string, unknown>[]; truncated: boolean; next: string | null } | null> {
    try {
      const result = asRecord(asRecord(JSON.parse(await this.cfg.exec(cli, [...args, '--json'], {})) as unknown).result)
      return {
        rows: asList(result[key]),
        truncated: result.truncated === true,
        next: str(result.nextCursor) ?? str(asRecord(result.page).nextCursor)
      }
    } catch {
      this.note(`the orca CLI call "${args.slice(0, 2).join(' ')}" failed`)
      return null
    }
  }

  /** A cursor-paged listing followed to its end, up to MAX_PAGES; `complete` is false when it was cut short. */
  private async orcaPaged(cli: string, args: string[], key: string): Promise<{ rows: Record<string, unknown>[]; complete: boolean } | null> {
    const rows: Record<string, unknown>[] = []
    let cursor: string | null = null
    for (let page = 0; page < MAX_PAGES; page++) {
      const got = await this.orcaPage(cli, cursor === null ? args : [...args, '--cursor', cursor], key)
      if (got === null) return null
      rows.push(...got.rows)
      if (got.next === null) return { rows, complete: true }
      cursor = got.next
    }
    return { rows, complete: false }
  }

  /** A listing with a `--limit` and a `truncated` flag: asked again with a larger limit once. */
  private async orcaLimited(cli: string, args: string[], key: string): Promise<{ rows: Record<string, unknown>[]; complete: boolean } | null> {
    const first = await this.orcaPage(cli, [...args, '--limit', String(LIST_LIMIT)], key)
    if (first === null || !first.truncated) return first && { rows: first.rows, complete: true }
    const more = await this.orcaPage(cli, [...args, '--limit', String(LIST_LIMIT_MAX)], key)
    return more && { rows: more.rows, complete: !more.truncated }
  }

  private async readOrca(repoRoot: string, taskPaths: string[], live: Live): Promise<void> {
    const cli = await this.orcaCli()
    if (cli === null) return
    const listed = await this.orcaLimited(cli, ['worktree', 'list'], 'worktrees')
    if (listed === null) return
    if (!listed.complete) this.note('the worktree inventory is incomplete: some task worktrees may be missing from the map')
    const all = listed.rows
    const repoId = str(all.find((w) => w.path === repoRoot)?.repoId)
    const own = all.filter((w) => (repoId !== null ? w.repoId === repoId : taskPaths.includes(String(w.path))) || w.path === repoRoot)
    const paths = new Set(own.map((w) => String(w.path)))
    live.worktrees = own.map((w) => ({ path: String(w.path), branch: String(w.branch ?? '').replace(/^refs\/heads\//, '') }))
    // Supervised workers, read with --full: each record's projection carries Orca's own per-dispatch
    // liveness verdict (observed by the execution host), its stage, its workspace and whether it needs
    // the owner. That verdict is the agent evidence for every worker kind: a structured Claude or Codex
    // worker has no terminal at all (its handle is structworker_*), so terminal presence cannot be the
    // test. A plain shell in a worktree never adds liveness (decision 0013, live check 2026-12-01).
    const inventory = await this.orcaPaged(cli, ['orchestration', 'worker-list', '--full', '--limit', String(PAGE_SIZE)], 'workers')
    if (inventory !== null && !inventory.complete) this.note('the worker inventory is incomplete: a long-running worker may be missing, so its task can show as unknown')
    const records = inventory === null ? null : inventory.rows.map(workerRecord)
    const workerHandles = new Set<string>()
    for (const r of records ?? []) {
      if (r.path !== null && paths.has(r.path) && (r.stage === 'succeeded' || r.stage === 'failed')) {
        ;(live.finishedWorkers ??= []).push({ dispatchId: r.dispatchId, path: r.path, outcome: r.stage })
      }
      if (r.path === null || !paths.has(r.path) || r.finished) continue
      if (r.handle !== null) workerHandles.add(r.handle)
      live.terminals.push({
        worktreePath: r.path,
        status: !r.live ? 'gone' : r.requiresAction ? 'blocked' : 'working',
        ids: [r.handle, r.dispatchId].filter((i): i is string => i !== null),
        agent: r.live,
        ...(r.observedAt !== null ? { observedAt: r.observedAt } : {})
      })
      if (r.unverified && !r.requiresAction) this.note('Orca cannot verify a worker\'s status, so its task shows as unknown')
    }
    const terminalList = await this.orcaLimited(cli, ['terminal', 'list'], 'terminals')
    if (terminalList === null) return
    if (!terminalList.complete) this.note('the terminal inventory is incomplete: some terminals may be missing from the map')
    for (const t of terminalList.rows) {
      if (!paths.has(String(t.worktreePath))) continue
      const ids = [str(t.handle), str(t.ptyId), t.tabId && t.leafId ? `${String(t.tabId)}:${String(t.leafId)}` : null, str(t.leafId)].filter((i): i is string => i !== null)
      if (ids.some((i) => workerHandles.has(i))) continue // a terminal worker is already listed above
      const connected = !(t.connected === false || t.orphaned === true)
      // Not a supervised worker: agent stays false unless a matching agent event says otherwise.
      live.terminals.push({ worktreePath: String(t.worktreePath), status: connected ? 'waiting' : 'gone', ids, agent: false })
    }
    if (records === null) {
      this.note('escalations are not mapped: the orca worker listing is unavailable')
      return
    }
    const found = new Set<string>()
    for (const r of records) if (r.requiresAction && !r.finished && r.path !== null && paths.has(r.path)) found.add(r.path)
    const inbox = await this.orcaPage(cli, ['orchestration', 'inbox', '--limit', String(PAGE_SIZE)], 'messages')
    if (inbox !== null) {
      if (inbox.rows.length >= PAGE_SIZE) this.note(`only the newest ${PAGE_SIZE} orchestration messages were read, so an older escalation may be missing`)
      for (const m of inbox.rows.filter((x) => x.type === 'escalation' && x.handled === false)) {
        const payload = asRecord(m.payload)
        const dispatch = str(payload.dispatchId)
        const taskId = str(payload.taskId)
        const r = records.find((w) => (dispatch !== null && w.dispatchId === dispatch) || (dispatch === null && taskId !== null && w.taskId === taskId))
        if (r && r.path !== null && paths.has(r.path) && !r.finished) found.add(r.path)
        else if (!r || r.path === null) this.note('an escalation could not be mapped to a worktree and is not shown')
      }
    }
    live.needsInput = [...found]
  }

  // --- GitHub ---------------------------------------------------------------------------

  private pullRequests(repoRoot: string): Promise<Live['prs']> {
    const pending = this.prInflight.get(repoRoot)
    if (pending) return pending
    const cached = this.prCache.get(repoRoot)
    if (cached && this.cfg.now() - cached.at < GH_INTERVAL_MS) return Promise.resolve(cached.prs)
    // The slot is taken before gh runs, so a second caller shares this fetch instead of starting one.
    const started = this.cfg.now()
    const fetch = this.fetchPullRequests(repoRoot).then((prs) => {
      this.prCache.set(repoRoot, { at: started, prs })
      return prs
    }).finally(() => this.prInflight.delete(repoRoot))
    this.prInflight.set(repoRoot, fetch)
    return fetch
  }

  private async fetchPullRequests(repoRoot: string): Promise<Live['prs']> {
    try {
      const out = await this.cfg.exec('gh', ['pr', 'list', '--state', 'all', '--json', 'number,headRefName,state,url', '--limit', '200'], { cwd: repoRoot })
      return asList(JSON.parse(out)).flatMap((p) => {
        const state = String(p.state).toLowerCase()
        const url = str(p.url)
        const head = str(p.headRefName)
        if (typeof p.number !== 'number' || url === null || head === null) return []
        return state === 'open' || state === 'merged' || state === 'closed' ? [{ number: p.number, headRefName: head, state, url }] : []
      })
    } catch (error) {
      const missing = (error as { code?: unknown }).code === 'ENOENT'
      this.note(missing ? 'GitHub pull request state is unavailable: the gh CLI is not installed' : 'GitHub pull request state is unavailable: gh failed (is it signed in?)')
      return null
    }
  }

  // --- commit trailers ------------------------------------------------------------------

  private async baseRef(repoRoot: string): Promise<string> {
    const known = this.baseCache.get(repoRoot)
    if (known !== undefined) return known
    let base = 'main'
    try {
      const out = (await this.cfg.exec('git', ['symbolic-ref', '--short', 'refs/remotes/origin/HEAD'], { cwd: repoRoot })).trim()
      if (SAFE_REF.test(out)) base = out
    } catch {
      // No origin/HEAD: the repository's `main`.
    }
    this.baseCache.set(repoRoot, base)
    return base
  }

  private async trailerTokens(repoRoot: string, branches: { task: number; branch: string }[]): Promise<Record<number, { in: number; out: number }>> {
    const found: Record<number, { in: number; out: number }> = {}
    const safe = branches.filter((b) => SAFE_REF.test(b.branch) && !b.branch.includes('..'))
    if (safe.length === 0) return found
    const base = await this.baseRef(repoRoot)
    for (const b of safe) {
      try {
        const out = await this.cfg.exec('git', ['log', '--format=%(trailers:key=Tokens,valueonly)', `${base}..${b.branch}`], { cwd: repoRoot })
        let sum = { in: 0, out: 0 }
        let seen = false
        for (const line of out.split('\n')) {
          const m = /^(?:Tokens:\s*)?(\d+)\/(\d+)$/.exec(line.trim())
          if (!m) continue
          seen = true
          sum = { in: sum.in + Number(m[1]), out: sum.out + Number(m[2]) }
        }
        if (seen) found[b.task] = sum
      } catch {
        // The branch is gone or unreadable: no inferred tokens for it.
      }
    }
    return found
  }
}
