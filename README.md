# crew64

A light development workflow for [Orca](https://orca.stably.ai) projects, shipped as a Claude Code plugin.

Claude runs the work in a repository. It makes small changes itself in an Orca worktree and hands bigger jobs to a DeepSeek worker. Every change goes through a pull request. A pull request that changes code gets one Codex review, read as advice. The bot account merges when CI is green.

The whole workflow is one page: [skills/orchestrator/SKILL.md](skills/orchestrator/SKILL.md).

## Install

1. Enable the plugin in a repository:

   ```sh
   bash <this repo>/tools/crew64-enable.sh /path/to/your/repo
   ```

   It turns the plugin on in `.claude/settings.json`, writes `.claude/crew64.json`, adds the orchestrator line to `CLAUDE.md`, registers the repository with Orca, adds a starter CI workflow on a first enable, commits, and installs the plugin for the repository. It also installs the `/harness-enable` skill, a wrapper for this script.

2. Optional, once per machine, for a bot account that pushes and merges:

   ```sh
   bash tools/bot/install-bot-identity.sh --name <login> --email <address> --token-command "<command that prints the token>"
   ```

   Then set `features.bot_identity` to `true` in the repositories that use it.

3. Start a Claude session in the repository and ask it to orchestrate, or run `crew64-orchestrate <repository path or Orca name> "<request>"` from any terminal (the enable script links it into `~/.local/bin`).

## Config

`.claude/crew64.json`, read from the main checkout:

```json
{
  "version": 1,
  "features": { "bot_identity": true },
  "platform": {
    "kind": "orca",
    "hosts": {
      "my-machine": {
        "hostnames": ["my-machine"],
        "dsh_profiles": { "0": "my-deepseek-profile" }
      }
    }
  }
}
```

`platform.hosts` names the DeepSeek profile on each machine that has one; the orchestrator uses the last entry of `dsh_profiles`. A machine without an entry uses a Claude worker instead. Files written by versions before 1.0.0 still load; their other keys are ignored.

## The review

The Codex review is not part of this plugin. The owner runs it as a scheduled Orca automation that comments on new pull requests. Without one, the orchestrator merges on green CI.

## Before 1.0.0

Versions up to 0.15 had a write guard, task tiers, a model ladder, a review status gate and a set of design records. They were removed in 1.0.0 to make the workflow fast. They are in the git history.
