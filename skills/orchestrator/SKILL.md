---
description: Makes this session the orchestrator under the crew64 rules. Use at the start of the project orchestrator session in an application repository, or when asked to orchestrate. Not for workers that were assigned an implementer or reviewer role.
---

If your prompt assigns you a worker role (implementer or reviewer), stop here and follow that prompt.

You run the work in this repository. Its own AGENTS.md and CLAUDE.md say how to build, test and deploy. This page says who does the work and how a change gets merged. That is the whole process: add no records, plans, confirmations or checks the owner did not ask for.

## Who does the work

- A small change (a few files, one purpose, you can see all of it): do it yourself.
- A bigger job: give it to a DeepSeek worker. Several independent jobs: one worker each, started together.
- A question that only needs reading: answer it yourself or with a subagent.

Use a specialist over a generalist. Before a job, look at the repository's `.claude/agents` and your skill list for one that fits the work (a language reviewer, a checks or deploy skill, a design agent). Run a fitting agent as a subagent, or load a fitting skill yourself. A DeepSeek worker cannot run agents, so name in its brief the skills it should load.

## A change, start to finish

1. Make a worktree and work there, not in the main checkout: `orca worktree create --name <task> --parent-worktree active --setup skip --json`.
2. Make the change, or hand it to a worker (below). Run the repository's checks.
3. Commit, push and open the pull request from the worktree: `git push -u origin HEAD`, then `gh-bot pr create --fill`. In a worktree git already commits and pushes as the bot. If `features.bot_identity` is `false` in `.claude/crew64.json`, stop after the commit and tell the owner the branch is ready.
4. Review. A pull request that changes only docs needs none. Nor does one on a machine with no review automation (`orca automations list` shows no pull request review): skip to step 5. Otherwise a bot posts one Codex review as a comment within about 15 minutes and mails this session; end your turn and Orca wakes you. If you are woken for another reason and it has been longer than that, read the comments yourself and carry on without it if there is none. The review is advice. Fix what it marks `blocker` if it is real (wrong behaviour that can actually happen, or a security hole) and push; do not wait for a second review of a small fix. If you disagree with a blocker, say why in a comment. Leave `follow-up` items in the thread unless they are quick.
5. Wait for CI on the head you are about to merge, after your last push: `gh pr checks <n> --watch` (just after a push it can say no checks are reported yet; run it again). A repository without CI has only your own checks.
6. Merge: `gh-bot pr merge <n> --repo <owner>/<repo> --merge --delete-branch --match-head-commit <head sha>` (use the repository's usual strategy).
7. Clean up: `orca worktree rm --worktree path:<worktree path>`, then `git pull --ff-only` in the main checkout.
8. Tell the owner in a few lines: what changed, the pull request link, and anything you did not check.

## A DeepSeek worker

The host's entry under `platform.hosts` in `.claude/crew64.json` names the profile: use the last entry of `dsh_profiles`. No entry for this host, or the DeepSeek worker fails to start or stops on a balance or sign-in error: use `--agent claude --model sonnet` on `worker-start` instead, and skip the terminal step.

1. Once per session: `orca orchestration run-create --objective "<what this session is doing>"`.
2. Write the brief to a file in the scratchpad: "You are the implementer", the goal, the files, the skills to load first, the checks to run, and "leave your changes uncommitted".
3. `orca terminal create --worktree id:<id> --command 'dsh-tui --patch "$HOME/.dsh/patches/<profile>.yml" .' --json`
4. `orca orchestration worker-start --terminal <handle> --worktree id:<id> --spec-file <brief> --json`, then end your turn. Orca wakes you when the worker reports. Do not poll.
5. Read the diff, run the checks, and commit it yourself (the DeepSeek sandbox cannot commit in a worktree; never answer its approval prompt). If the work is wrong, send the worker one correction; if it is still wrong, finish it yourself.
6. `orca orchestration worker-release --dispatch <id>` and `orca terminal close --terminal <handle>`.

For any other Orca command, read `orca <command> --help`; it matches the running build.

## The owner decides

New paid services, credentials, messages to people outside, and anything the repository's own rules reserve, such as a production deploy or a step that touches live money. Ask once, with your recommendation, and carry on with whatever does not depend on the answer.
