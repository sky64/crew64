"""Local Claude Code hook. Read Orca's shared meter and retain recovery pointers."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

HOME = Path.home()
METER = HOME / ".config/orca/orca-usage-readings.json"
STATE = HOME / ".local/state/crew64/checkpoints"
SERIES = "local|claude|default|session"
POLICY = {
    0: "Normal dispatch.",
    60: "Prefer lower-cost eligible workers. Limit concurrent Opus launches.",
    75: "Finish current work. Defer new large batches.",
    85: "Checkpoint now. Finish outstanding reviews. Defer expensive new work.",
    95: "Reserve capacity for recovery and handoffs. Defer new tasks until reset.",
}


def budget(now):
    try:
        series = json.loads(METER.read_text())["series"][SERIES]
        stamp, percent, reset = series["points"][-1]
        if (series["windowMinutes"] == 300 and 0 <= now - stamp <= 1200
                and 0 <= percent <= 100 and now < reset <= stamp + 18060):
            band = max(n for n in POLICY if n <= percent)
            end = time.strftime("%H:%M %Z", time.localtime(reset))
            return f"Claude 5h {percent}% at last reading, reset {end}. {POLICY[band]}"
    except (OSError, ValueError, KeyError, IndexError, TypeError, OverflowError):
        pass
    return "Claude 5h meter unavailable or stale. Check usage before large batches."


def history():
    """Compare observed windows without assigning account usage to any one model."""
    windows = {}
    for stamp, percent, reset in json.loads(METER.read_text())["series"][SERIES]["points"]:
        if reset:
            windows.setdefault(round(reset / 60) * 60, []).append((stamp, percent))
    print("Local window start   Peak   First >=75%   First >=95%")
    for reset, points in sorted(windows.items())[-12:]:
        start = reset - 18000
        first = [next((f"{(t-start)//60} min" for t, p in points if p >= n), "—")
                 for n in (75, 95)]
        label = time.strftime("%Y-%m-%d %H:%M", time.localtime(start))
        print(f"{label}     {max(p for _, p in points):3}%   {first[0]:13} {first[1]}")


def git(cwd, *args):
    result = subprocess.run(["git", "-C", cwd, *args], capture_output=True,
                            text=True, timeout=2, env={**os.environ, "GIT_OPTIONAL_LOCKS": "0"})
    return result.stdout.strip() if result.returncode == 0 else ""


def checkpoint(data, cwd, now, action, message):
    session = data.get("session_id", "")
    if not re.fullmatch(r"[a-zA-Z0-9_-]{1,128}", session):
        return
    STATE.mkdir(parents=True, exist_ok=True, mode=0o700)
    entry = dict(time=now, cwd=str(cwd), session=session, event=action,
                 head=git(cwd, "rev-parse", "HEAD"), branch=git(cwd, "branch", "--show-current"),
                 changes=git(cwd, "status", "--porcelain", "-uno").splitlines()[:60],
                 transcript=data.get("transcript_path"), budget=message)
    raw = data.get("tool_input", {}).get("command", "")
    entry["dispatches"] = re.findall(r"\bdispatch_[a-zA-Z0-9_-]+", raw)[:12]
    with (STATE / (session + ".jsonl")).open("a") as out:
        out.write(json.dumps(entry) + "\n")


def main(data):
    event = data["hook_event_name"]
    tool = data.get("tool_name")
    action = event
    if tool == "Bash":
        match = re.search(r"\borca\s+(?:orchestration\s+(worker-start|worker-release|worker-done|run-create)|"
                          r"(worktree create|terminal create|agent launch))\b|\bgh pr (merge)\b",
                          data.get("tool_input", {}).get("command", ""))
        if not match:
            return
        action = next(x for x in match.groups() if x)
    cwd = Path(data["cwd"]).resolve()
    common = git(cwd, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if not common:
        return
    root = Path(common).parent
    trusted = git(cwd, "config", "--global", "--get-all", "crew64.trustedRoot").splitlines()
    if str(root) not in trusted or not (root / ".claude/crew64.json").is_file():
        return
    now = int(time.time())
    message = budget(now)
    if event in ("PreToolUse", "SessionStart", "UserPromptSubmit"):
        if event == "PreToolUse" and action in ("worker-release", "worker-done", "merge"):
            return
        if event == "SessionStart":
            message += (" Use Sonnet 5.5 for routine crew64 planning, Opus 5.5 for complex or risky plans."
                        " Keep required reviews. Recovery logs are in ~/.local/state/crew64/checkpoints/ by session ID.")
        print(json.dumps({"hookSpecificOutput": {"hookEventName": event, "additionalContext": message}}))
    else:
        checkpoint(data, cwd, now, action, message)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        if sys.argv[1:] == ["history"]:
            history()
        elif sys.argv[1:] == ["status"]:
            print(budget(int(time.time())))
        else:
            main(json.load(sys.stdin))
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired):
        print("crew64 budget hook unavailable", file=sys.stderr)
