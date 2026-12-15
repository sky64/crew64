"""Offline coverage for the local usage hook."""
import io
import json
import runpy
import subprocess
import tempfile
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

module = runpy.run_path(str(Path(__file__).with_name("crew64-budget.py")))
budget = module["budget"]
main = module["main"]
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    (root / ".claude").mkdir()
    (root / ".claude/crew64.json").write_text("{}")
    meter = root / "meter"
    state = root / "checkpoints"
    def fake_git(cwd, *args):
        if args[-1] == "--git-common-dir":
            return str(root / ".git")
        return str(root) if args[0] == "config" else ""
    with patch.dict(main.__globals__, METER=meter, STATE=state, git=fake_git):
        for percent, band in [(0,0),(59,0),(60,60),(74,60),(75,75),(84,75),(85,85),(94,85),(95,95),(100,95)]:
            meter.write_text(json.dumps({"series": {module["SERIES"]: {
                "windowMinutes": 300, "points": [[1000, percent, 2500]]}}}))
            assert module["POLICY"][band] in budget(1001)
        assert "unavailable" in budget(2201) and "unavailable" in budget(2500)
        meter.write_text("invalid")
        assert "unavailable" in budget(1001)
        data = dict(cwd=folder, session_id="test", tool_name="Bash",
                    tool_input={"command": "orca orchestration worker-start --spec private"})
        with redirect_stdout(io.StringIO()) as result:
            main(dict(data, hook_event_name="PreToolUse"))
        assert "additionalContext" in json.loads(result.getvalue())["hookSpecificOutput"]
        main(dict(data, hook_event_name="PostToolUse"))
        main(dict(data, hook_event_name="Stop", tool_name=None))
        main(dict(data, hook_event_name="Stop", tool_name=None, session_id="../bad"))
        rows = (state / "test.jsonl").read_text()
        assert "private" not in rows and len(rows.splitlines()) == 2
        assert not (root / "bad.jsonl").exists()
        def post(command, **extra):
            main(dict(data, hook_event_name="PostToolUse", session_id="dispatch",
                      tool_input={"command": command}, **extra))

        post('orca orchestration send --type status --body "--type worker_done"')
        post('orca orchestration send --body "--type=worker_done"')
        post("orca orchestration send --type status --body-file - <<'EOF'\n--type worker_done\nEOF")
        post("orca orchestration send --type status --body-file - <<'EOF' # report\n--type worker_done\nEOF")
        post("orca orchestration send --type status # --type worker_done")
        assert not (state / "dispatch.jsonl").exists()
        post('orca orchestration send --from run:abc --type worker_done '
             '--dispatch-id ctx_845ced715f8d --body "private ctx_unrelated" '
             '--subject "--dispatch=ctx_unrelated"')
        post('"$ORCA_CLI_COMMAND" orchestration send --type=worker_done '
             """--payload '{"dispatchId":"ctx_8ce577fefdcf"}'""")
        post('orca orchestration worker-release --dispatch dispatch_old')
        post('orca orchestration worker-start --json', tool_response={
            "stdout": '{"result":{"dispatchId":"ctx_001122aabbcc"},"private":"omitted"}'})
        for body in ("Review --dispatch-id ctx_private", "It's done"):
            post("orca orchestration send --type worker_done \\\n"
                 "  --dispatch-id ctx_001122aabbcc --body-file - <<'EOF'\n" + body + "\nEOF")
        post('orca orchestration send --type worker_done --dispatch-id ctx_001122aabbcc '
             """--body "$(cat <<'EOF'\nIt's done --dispatch-id ctx_private\nEOF\n)" """)
        for body in ('"first line\nsecond line"',
                     """\"$(cat <<'EOF'\nIt's "done" --dispatch-id ctx_private\nEOF\n)\""""):
            post(f"orca orchestration send --type worker_done --subject done --body {body} "
                 "--task-id task_bc6badabd939 --dispatch-id ctx_8efb246d616c --outcome succeeded")
        post("orca orchestration send --type worker_done --dispatch-id ctx_real "
             "--body-file - <<'EOF' # report\nReview --dispatch-id ctx_private\nEOF")
        post("orca orchestration send --type worker_done --subject '# report' "
             "--dispatch-id ctx_real # --dispatch-id ctx_private")
        log = (state / "dispatch.jsonl").read_text()
        assert "private" not in log and "ctx_unrelated" not in log
        assert [(r["event"], r["dispatches"]) for r in map(json.loads, log.splitlines())] == [
            ("worker-done", ["ctx_845ced715f8d"]),
            ("worker-done", ["ctx_8ce577fefdcf"]),
            ("worker-release", ["dispatch_old"]),
            ("worker-start", ["ctx_001122aabbcc"]),
            ("worker-done", ["ctx_001122aabbcc"]),
            ("worker-done", ["ctx_001122aabbcc"]),
            ("worker-done", ["ctx_001122aabbcc"]),
            ("worker-done", ["ctx_8efb246d616c"]),
            ("worker-done", ["ctx_8efb246d616c"]),
            ("worker-done", ["ctx_real"]),
            ("worker-done", ["ctx_real"]),
        ]

    # Exercise real porcelain output, including both index and worktree columns.
    def git(*args):
        subprocess.run(["git", "-C", folder, *args], check=True, capture_output=True)

    git("init", "-q")
    (root / "first").write_text("before\n")
    git("add", "first")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid",
        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "base")
    (root / "first").write_text("after\n")
    (root / "second").write_text("staged\n")
    git("add", "second")
    with patch.dict(main.__globals__, STATE=state):
        module["checkpoint"]({"session_id": "git"}, root, 1001, "Stop", "test")
    assert json.loads((state / "git.jsonl").read_text())["changes"] == [" M first", "A  second"]
print("Budget boundaries, fallback, dispatch guidance and private checkpoints passed")
