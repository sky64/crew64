# crew64

This repository is a Claude Code plugin for projects that run on Orca. It ships one skill, `skills/orchestrator/SKILL.md`, which is the whole workflow, plus the tools that let agents push and merge as a bot account.

## Working here

- Follow the orchestrator skill. Work in an Orca worktree, open a pull request, merge when `ci` is green.
- Keep it small. The skill is one page on purpose: when something goes wrong, fix the cause or delete a step; do not add a rule, a check, a record or a script unless the owner asks for one.
- This repository is public. Leave out private repository names, spend figures, host names, session ids and local paths.
- Never print or read credential values. The bot token comes from the owner's secret manager at push time.

## Checks

Runtime floor: Python 3.13+ and bash on Linux. CI (job `ci`) runs these on every pull request:

- `bash -n` on the shell scripts under `tools/`, `python3 -m py_compile` on the Python files.
- `bash tools/test-crew64-config.sh`
- `bash tools/bot/test-bot-scripts.sh`
- `bash tools/test-crew64-enable.sh`
- `bash tools/test-ci-template.sh`
- `bash tools/test-crew64-orchestrate.sh`

Run `claude plugin validate .` locally when plugin files change.

## Layout

| Path | What it is |
|---|---|
| `skills/orchestrator/SKILL.md` | The workflow |
| `skills/plan-tooling/SKILL.md` | Picks the skills and tools a plan should name |
| `tools/crew64-enable.sh` | Enables the plugin in a repository |
| `tools/crew64_config.py` | Reads `.claude/crew64.json` |
| `tools/crew64-orchestrate` | Starts an orchestrator session in a repository |
| `tools/bot/` | Bot identity: `gh-bot`, the git credential helper, the installer |
| `config/` | Default config and the starter CI files |
