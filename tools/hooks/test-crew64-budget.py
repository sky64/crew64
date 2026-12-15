"""Offline coverage for the local usage hook."""
import io
import json
import runpy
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
print("Budget boundaries, fallback, dispatch guidance and private checkpoints passed")
