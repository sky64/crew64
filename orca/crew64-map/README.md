# crew64 map

An Orca sidebar panel that shows the focused repository's crew64 plan: one row per task with its
state (colour and word), tier, rung, mode, model, review cycles, escalations, tokens and links,
and footer totals for the plan. Design: `docs/superpowers/specs/2026-11-19-crew64-map-design.md`;
decision: `docs/decisions/0010-crew64-map.md`.

The panel only shows. It never stops, dispatches, approves or edits; it opens links (a task's
worktree in Orca, its pull request in the browser) and switches which plan or repository it views.
A value marked `~` is inferred, `—` is unknown. With `features.build_map` off for the repository
it says so; with no plan in progress it says "No plan in progress."

## Files

- `src/panel.tsx`: the panel. On setup it requests `view.lease` at once and every 30 s while it is
  mounted (the worker treats the panel as open while a lease is under 90 s old and polls Orca and
  GitHub only then), requests `view`, and redraws on each `view` post event.
- `src/main.ts`: the worker. It reads the ledger, Orca and GitHub through `src/sources.ts`, folds
  them with `src/fold.ts` and answers `view`, `selectPlan`, `selectRepo` and `workspace.id`.
- `src/protocol.ts`: the panel/worker contract, types for both sides.
- `src/panel.check.ts`: the scenarios `orca plugin check` renders (ok, off, no-plan, ambiguous, error).

Orca transpiles both entry files when they load, so there is no build step.

## Install

A plugin belongs to one Orca server, and its worker reads that server's ledger, git and `gh`. Install
it on each Orca server whose repositories it should map (decision 0010):

```sh
orca plugin install <folder or repo> --approve
```

Run it against the server with `--environment <name>` for a remote one. `--approve` grants the
trusted worker its capabilities; the owner approves per server.

## Develop

```sh
orca plugin types .        # writes .orca/types (git-ignored)
orca plugin test .
npx tsc --noEmit -p .
orca plugin validate .
orca plugin check .
```
