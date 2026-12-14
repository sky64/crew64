# 0014: The guard allows safe sync commands in the main checkout

Date: 2026-12-14. Status: accepted. The owner asked for the change on 2026-12-14; crew64 0.14.0 implements it.

## Context

The owner wrote on 2026-12-14: "please change that guard, it is slowing up things. I am going on your recommendation 95% of the time". "That guard" is `tools/hooks/orchestrator-guard.py`.

In one evening the guard made the owner run five commands by hand that he would have approved anyway:

- `git pull --ff-only` after a bot merge. Local `main` stayed behind `origin/main`, and the guard reads its config from the main checkout, so a merged config fix was not live.
- `git branch -d` for 34 merged branches.
- `git fetch --prune` for 31 stale tracking refs.

`fetch` and `pull` were in `GIT_DENY`, and `branch -d` was denied as "git branch with a non-listing option". The harness had no sanctioned way to sync the main checkout.

crew64 0.12.0 allowed a read-only `git fetch` and `b080cf3` dropped it the same night. A Codex review found that repository config, not only argv, decides where a fetch writes: a `remote.<name>.fetch` refspec into `refs/heads/`, a mirror remote, `pruneTags`, and legacy remote files. This record keeps the narrow forms and closes those paths.

## Decision

From the main checkout the guard allows exactly these Bash forms, and nothing else changes:

| Command | Allowed form | Why it is safe |
|---|---|---|
| `git fetch` | Flags only from `--prune`/`-p`, `--tags`, `--all`, `--quiet`/`-q`, `--verbose`/`-v`. At most one positional argument, the name of a configured remote. | Updates remote-tracking refs only. A refspec could overwrite a local branch; a URL or path in place of a remote name is denied. |
| `git pull --ff-only` | `--ff-only` required, `-q`/`--quiet` and `-v`/`--verbose` at most. No refspec, no branch or remote argument. | A fast-forward refuses on divergence and on conflicting local changes. With no argument it only brings in the current branch's own upstream, which went through the merge gate. |
| `git branch -d` / `--delete` | One or more named branches, no other flag. | Git refuses to delete an unmerged branch with `-d`. |
| `git remote prune` | Configured remote names, `-n`/`--dry-run` at most. | Removes stale tracking refs only. |
| `git worktree prune` | `-n`/`--dry-run` and `-v`/`--verbose` at most. No `--expire`. | Removes records of worktrees whose directories are already gone. |

Every flag is matched as a whole token. A `--flag=value` spelling, a combined short flag such as `-df` or `-pq`, and `--` are unknown and deny.

A sync form is allowed only as a plain `git <subcommand>`:

- `git` is the literal first word: not `./git` or `/usr/bin/git`.
- The subcommand is the token right after `git`, so no global option (`-c`, `-C`, `--git-dir`, `--work-tree`, `--exec-path`, `--config-env`, `--no-pager`) comes first.
- No environment assignment (`GIT_SSH_COMMAND=...`, `GIT_DIR=...`, `GIT_CONFIG_COUNT=...`) and no wrapper (`env`, `sudo`, `command`, `nice`, `time`) comes first.
- No segment of the same command changes the shell's directory or environment: `cd`, `pushd`, `popd`, `export`, `declare`, `source`, `eval`, `exec`, a bare assignment, or a function definition (which could shadow `git`), among others.

The guard reads git state in the main checkout to check what the tokens cannot show:

- Remote names come from `git remote`. If that cannot run, a remote argument denies.
- `fetch`, `pull` and `remote prune` deny when any `remote.*.fetch` refspec writes outside `refs/remotes/` (negative and source-only refspecs pass), when a remote is a mirror, when `fetch.pruneTags` or `remote.*.pruneTags` is set, or when a file exists under `.git/remotes/` or `.git/branches/`. A config that cannot be read denies.
- `pull` denies unless the current branch's `branch.<name>.remote` is a configured remote. Without that check, `branch.<name>.remote=.` would let `pull --ff-only` fast-forward to a local, unreviewed branch.

Chains are checked segment by segment. `git fetch --prune && git pull --ff-only` is allowed. `git fetch && git reset --hard origin/main` is denied by its second segment. Worktree behaviour is unchanged, because Bash is not checked there.

## What stays denied, and why

- `git merge --ff-only <ref>` and `git pull --ff-only <remote> <branch>`. Where `features.bot_identity` is off, the owner fast-forwarding main to a reviewed branch is the human merge gate. Either form would let an orchestrator merge an unreviewed branch locally.
- `git branch -D`, `--force`, `-f`, `-m`, `-M`, `-c`, `-C`, `-r`, and `-d` combined with any of them.
- `reset`, `checkout`, `switch`, `restore`, `clean`, `push`, `commit`, and every other mutating subcommand.
- Command substitution and output redirects to files: unchanged.
- `features.orchestrator_guard` still defaults to on.

## Configuration

`guard.sync_commands` in the trusted main checkout's `.claude/crew64.json`, read the same way as `guard.allow_paths`:

| State | Sync forms |
|---|---|
| No trusted root, no config file, no `guard` section, or no key | On (the shipped default) |
| `true` | On |
| `false` | Off |
| A value that is not a boolean, or a `guard` that is not an object | Off |
| A config file that exists but cannot be read or parsed, or has the wrong version | Off |

There is no environment override. `crew64_config.py check` reports `guard.sync_commands must be true or false`. `config/crew64.defaults.json` lists no `guard` defaults, so it is unchanged; the default lives in `crew64_config.sync_commands`.

## Requirement 5: `pull --ff-only` and `pull.rebase`

Experiment on the git installed here, 2.56.1, in a throwaway repository with a diverged branch (one local commit, one upstream commit):

| Config | `git pull --ff-only` | Commits after |
|---|---|---|
| `pull.rebase=true` | `fatal: Not possible to fast-forward, aborting.`, exit 128 | Unchanged |
| `branch.main.rebase=true` | Same, exit 128 | Unchanged |
| `branch.main.rebase=interactive` | Same, exit 128 | Unchanged |
| `pull.ff=false` | Same, exit 128 | Unchanged |
| `pull.rebase=true`, `rebase.autoStash=true` | Same, exit 128 | Unchanged |
| `pull.rebase=true`, branch not diverged | `Fast-forward`, exit 0 | Fast-forwarded |
| Dirty tree touching an incoming file | `Your local changes ... would be overwritten by merge`, exit 1 | Unchanged |

On this git, `--ff-only` wins over a configured rebase: no commit was rewritten or created. The guard therefore does not require `--no-rebase`. It denies `--rebase` and `-r` on the command line, and the guard's denial of `git config` writes keeps the rebase settings where they are. If a later git changes this, adding `--no-rebase` to the required flags is the fix.

## Requirement 6: `pull --ff-only` off the default branch

Allowed. A fast-forward of the current branch from its own upstream is safe on any branch, and the upstream check above still applies. No reason to restrict it was found.

## Consequences

- After a bot merge the orchestrator runs `git fetch --prune` and `git pull --ff-only` in the main checkout itself, and removes the local branches of tasks it merged with `git branch -d`. The owner no longer runs these by hand.
- A merged change to `.claude/crew64.json` is live in the main checkout as soon as the orchestrator pulls.
- The guard is still a tripwire, not a security boundary. Hooks (`post-merge`, `reference-transaction`) and config such as `core.sshCommand` already run code under read-only git commands, and a worker that writes the main checkout's `.git` through Bash is the documented limit (docs/05, Enforcement).

## How to revert

- In one repository, set `"guard": {"sync_commands": false}` in its main checkout's `.claude/crew64.json`. All five forms deny as before.
- In the plugin, revert the 0.14.0 commit. The sync code is isolated in `SyncContext`, `sync_form_ok`, `is_sync_segment` and `configured_sync_commands` in `tools/hooks/orchestrator-guard.py`, and `sync_commands` in `tools/crew64_config.py`.
