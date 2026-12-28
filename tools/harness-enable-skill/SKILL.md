---
name: harness-enable
description: >-
  Enable the crew64 Claude Code plugin (the orchestrator skill and
  the bot identity tools) in a repository, register the repo with Orca, set its
  base ref, add the orchestrator line to CLAUDE.md, and commit. Use when the
  user says "/harness-enable", "enable the harness", "harness this repo", or
  "set up the dev system in <repo>".
---

# Harness enable

Run the script with the repository path (defaults to the current directory):

```sh
bash ~/.claude/skills/harness-enable/enable.sh /path/to/repo [--config <crew64.json>] [--no-commit] [--no-skill] [--ci] [--no-ci]
```

Flags: `--no-commit` leaves the files staged but uncommitted; `--no-skill` skips refreshing this wrapper; `--ci` adds the starter CI files to a repository that was already enabled; `--no-ci` skips the CI step. `enable.sh --print-real` prints the plugin script this wrapper forwards to.

What it does, in order:

1. Installs or refreshes this user-level wrapper so it forwards to the plugin's `tools/crew64-enable.sh` wherever that checkout lives.
2. Merges `extraKnownMarketplaces` and `enabledPlugins` for `crew64@crew64` into the repository's `.claude/settings.json`, keeping any existing keys, and writes `.claude/crew64.json` from `--config`, otherwise from the per-machine default `${XDG_CONFIG_HOME:-~/.config}/crew64/crew64.json` when it exists, otherwise from the plugin defaults.
3. Registers the main checkout as `crew64.trustedRoot` in your global git config and appends the orchestrator line to `CLAUDE.md` (through the symlink when it is one), creating the file if needed.
4. Adds a starter CI workflow (`.github/workflows/ci.yml` with the job `ci`, plus `.github/ci.sh`) on a first enable or with `--ci`; a re-run without `--ci` and a repository that already has workflow files get nothing. When CI is present it prints — without running it — the `gh api` branch-protection command that makes `ci` a required check on the default branch; relay that command to the owner, do not run it.
5. Registers the repository with Orca if it is not registered, and sets the Orca base ref to the remote default branch.
6. Commits the files on the current branch unless `--no-commit`.
7. Installs the plugin for the repository (`claude plugin install crew64@crew64 --scope project`), registering the crew64 marketplace first on a machine that does not have it. Without this Claude Code does not load the plugin and the orchestrator skill is unknown.

Report the output to the user. Relay the printed branch-protection command to the owner; do not run it yourself. When the output says the plugin was installed, remind them that new Claude Code sessions load it once the folder is trusted; when it says the install failed or the CLI was not found, relay the commands it printed. Remind them that Orca's per-repo setup script is a UI setting to check before creating worktrees with setup enabled. Application-specific specialists go in the repository's own `.claude/agents/`.
