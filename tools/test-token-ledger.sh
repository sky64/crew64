#!/usr/bin/env bash
# Test for tools/token_ledger.py. Every fixture is synthetic and generated into a
# temporary directory at run time; no real log is read (HOME is redirected and every
# root is passed explicitly).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LEDGER="$ROOT/tools/token_ledger.py"
PY="${PYTHON:-python3}"
PYABS="$(command -v "$PY")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
FX="$TMP/fx"
SENT="SENTINEL_BODY_7f3a"
LABEL="Claude Code estimate, not a bill"
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# run [args]: all roots point into the fixture tree, HOME is a decoy, Orca defaults to a missing binary.
export ORCA_CLI_COMMAND="$TMP/no-such-orca"
run() {
  HOME="$TMP/home" "$PY" -I "$LEDGER" --claude-root "$FX/claude" --codex-root "$FX/codex" \
    --dsh-root "$FX/dsh" "$@"
}
# chk NAME JSONFILE EXPR: EXPR is Python with d (parsed output), row(task, role, agent, model) and tok(row).
# eval() runs only the literal expressions written in this file, never data from a log.
cat > "$TMP/chk.py" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
def row(task, role=None, agent=None, model=None):
    m = [r for r in d["rows"] if r["task"] == task and (role is None or r["role"] == role)
         and (agent is None or r["agent"] == agent) and (model is None or r["model"] == model)]
    assert len(m) == 1, ("expected one row", task, role, agent, model, len(m))
    return m[0]
def tok(r):
    t = r["tokens"]
    return (t["input"], t["cache_read"], t["cache_creation"], t["output"])
sys.exit(0 if eval("(" + sys.argv[2] + "\n)") else 1)
EOF
chk() { "$PY" -I "$TMP/chk.py" "$2" "$3" 2>"$TMP/chk.err" && ok "$1" || { bad "$1"; tail -3 "$TMP/chk.err"; }; }

# ---- fixture generator -------------------------------------------------------
cat > "$TMP/gen.py" <<'EOF'
import json, os, sys, datetime as dt
FX, SENT = sys.argv[1], sys.argv[2]
MARK = "You are working inside Orca, a multi-agent IDE. You are a dispatched worker. "

def write(path, lines, tail=""):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for ln in lines:
            f.write((ln if isinstance(ln, str) else json.dumps(ln)) + "\n")
        f.write(tail)

def usage(i, cr, cc, o):
    return {"input_tokens": i, "cache_read_input_tokens": cr,
            "cache_creation_input_tokens": cc, "output_tokens": o}

def asst(sid, cwd, ts, mid, model, u, blocks=None):
    return {"type": "assistant", "timestamp": ts, "cwd": cwd, "sessionId": sid, "gitBranch": "b",
            "version": "1", "message": {"id": mid, "model": model, "role": "assistant",
            "content": blocks or [{"type": "text", "text": SENT}], "usage": u}}

def user(sid, cwd, ts, content):
    return {"type": "user", "timestamp": ts, "cwd": cwd, "sessionId": sid,
            "message": {"role": "user", "content": content}}

def cost(sid, total):
    return {"type": "cost-state", "sessionId": sid, "totalCostUSD": total,
            "modelUsage": {"opus-test": {"costUSD": total}}}

OPUS, SONNET = "opus-test", "sonnet-test"
P = FX + "/claude/-p1/"
ORCH, IMPL, MISC, MISC2 = "/w/orch-main", "/w/impl-task", "/w/misc", "/w2/misc"
spawn = [{"type": "tool_use", "name": "Bash",
          "input": {"command": "orca orchestration worker-start --agent codex " + SENT}}]

# S1: dispatched, and launches a worker: a worker (role order). m1 on three lines (output grows), synthetic call, malformed + truncated lines.
write(P + "sess-orch.jsonl", [
    user("sess-orch", ORCH, "2026-11-10T09:59:00Z", [{"type": "text", "text": MARK + SENT}]),
    asst("sess-orch", ORCH, "2026-11-10T10:00:00Z", "m1", OPUS, usage(100, 1000, 200, 10)),
    asst("sess-orch", ORCH, "2026-11-10T10:00:00Z", "m1", OPUS, usage(100, 1000, 200, 20)),
    asst("sess-orch", ORCH, "2026-11-10T10:00:00Z", "m1", OPUS, usage(100, 1000, 200, 30), spawn),
    cost("sess-orch", 1.0),
    asst("sess-orch", ORCH, "2026-11-10T10:00:01Z", "m2", "<synthetic>", usage(9999, 9999, 9999, 9999)),
    "this is not json {",
    asst("sess-orch", ORCH, "2026-11-12T23:59:59Z", "m3", OPUS, usage(50, 500, 0, 5)),
    cost("sess-orch", 3.0),
], tail='{"type":"assistant","message":{"id":"m9","model":"opus-test","usage":{"input_tok')
# Resumed file repeats m1 under the original session id; it must not be counted twice.
write(P + "sess-orch-resumed.jsonl", [
    asst("sess-orch", ORCH, "2026-11-10T10:00:00Z", "m1", OPUS, usage(100, 1000, 200, 30)),
])
# Subagent of S1: takes S1's task and role.
write(P + "sess-orch/subagents/agent-a1.jsonl", [
    user("sess-orch", ORCH, "2026-11-12T07:59:00Z", [{"type": "text", "text": SENT}]),
    asst("sess-orch", ORCH, "2026-11-12T08:00:00Z", "m4", SONNET, usage(10, 100, 0, 4)),
])
# S2: dispatched worker with a pull request.
write(P + "sess-impl.jsonl", [
    user("sess-impl", IMPL, "2026-11-12T08:59:00Z", [{"type": "text", "text": MARK + SENT}]),
    asst("sess-impl", IMPL, "2026-11-12T09:00:00Z", "m5", SONNET, usage(20, 200, 100, 50)),
    {"type": "pr-link", "sessionId": "sess-impl", "prNumber": 7, "prUrl": "u",
     "prRepository": "o/r", "timestamp": "2026-11-12T09:01:00Z"},
    cost("sess-impl", 1.0),
])
# S3: plain chat (string content). S4: quotes the marker in the middle of other text.
write(P + "sess-misc.jsonl", [
    user("sess-misc", MISC, "2026-11-12T23:58:00Z", "just a chat " + SENT),
    asst("sess-misc", MISC, "2026-11-13T00:00:00Z", "m6", OPUS, usage(5, 50, 0, 2)),
    cost("sess-misc", 1.0),
])
write(P + "sess-quote.jsonl", [
    user("sess-quote", MISC2, "2026-11-13T04:59:00Z",
         [{"type": "text", "text": "x" * 300 + " quote: " + MARK + SENT}]),
    asst("sess-quote", MISC2, "2026-11-13T05:00:00Z", "m10", OPUS, usage(3, 30, 0, 1)),
    cost("sess-quote", 1.0),
])
# unreadable file: dangling symlink
os.symlink("/nonexistent-token-ledger-target", P + "broken.jsonl")

# ---- Codex ----
def cx(ts, typ, payload):
    return {"timestamp": ts, "type": typ, "payload": payload}
def tc(ts, i, cached, o, cw=0):
    t = {"input_tokens": i, "cached_input_tokens": cached, "cache_write_input_tokens": cw,
         "output_tokens": o, "reasoning_output_tokens": 0, "total_tokens": i + o}
    return cx(ts, "event_msg", {"type": "token_count", "info": {"total_token_usage": t, "last_token_usage": t}})
def dispatch(ts):
    return cx(ts, "response_item", {"type": "message", "role": "user",
              "content": [{"type": "input_text", "text": MARK + SENT}]})
C = FX + "/codex/2026/11/12/"
write(C + "rollout-a.jsonl", [
    cx("2026-11-12T10:00:00Z", "session_meta", {"id": "cx-a", "timestamp": "2026-11-12T10:00:00Z", "cwd": "/w/review-task"}),
    cx("2026-11-12T10:00:01Z", "turn_context", {"model": "gpt-test", "effort": "high"}),
    dispatch("2026-11-12T10:00:02Z"),
    tc("2026-11-12T10:01:00Z", 100, 40, 10),
    tc("2026-11-12T10:01:00Z", 100, 40, 10),
    cx("2026-11-12T10:01:30Z", "event_msg", {"type": "token_count", "info": None}),
    dispatch("2026-11-12T10:02:00Z"),
    cx("2026-11-12T10:02:30Z", "response_item", {"type": "function_call", "arguments": '{"cmd": "ls ' + SENT + '"}'}),
    tc("2026-11-12T10:03:00Z", 300, 100, 30),
    tc("2026-11-12T10:05:00Z", 600, 200, 50),
])
write(C + "rollout-b.jsonl", [
    cx("2026-11-12T11:00:00Z", "session_meta", {"id": "cx-b", "timestamp": "2026-11-12T11:00:00Z", "cwd": "/w/review-b"}),
    cx("2026-11-12T11:00:01Z", "turn_context", {"model": "gpt-test", "reasoning_effort": "low"}),
    dispatch("2026-11-12T11:00:02Z"),
    tc("2026-11-12T11:01:00Z", 80, 30, 10),
])

# ---- dsh (plain JSONL; the test script compresses it) ----
t0 = int(dt.datetime(2026, 11, 12, 12, tzinfo=dt.timezone.utc).timestamp() * 1000)
def asm(seq, ms, i, o, cr, cw):
    u = {"inputTokens": i, "outputTokens": o, "totalTokens": i + o + cr, "cacheReadTokens": cr, "cacheWriteTokens": cw}
    return {"type": "assistant/message", "seq": seq, "time": t0 + ms, "data": {
        "turn": 1, "step": seq, "message": {"role": "assistant", "content": [{"type": "text", "text": SENT}],
        "source": {"kind": "model", "provider": "p", "model": "dsh-model"}, "id": "x"}, "usage": u,
        "stream": [{"type": "usage", "time": t0 + ms, "chunk": {"usage": u}},
                   {"type": "usage", "time": t0 + ms, "chunk": {"usage": u}}]}}
write(FX + "/dsh-plain/session.jsonl", [
    {"type": "session", "version": 4, "id": "d1", "createdAt": t0, "cwd": "/w/dsh-task"},
    {"type": "user/message", "seq": 1, "time": t0 + 1000, "data": {"role": "user", "source": {"kind": "user"},
     "content": [{"type": "text", "text": "Please carry out this task. Brief follows.\n" + MARK + SENT}]}},
    asm(2, 10000, 1000, 100, 500, 50),
    {"type": "tool/call", "seq": 3, "time": t0 + 20000, "data": {"callId": "c", "name": "bash", "arguments": "echo " + SENT}},
    asm(4, 30000, 200, 20, 100, 0),
    {"type": "turn/end", "seq": 5, "time": t0 + 90000, "data": {}},
])
EOF
"$PY" -I "$TMP/gen.py" "$FX" "$SENT" || { bad "fixture generation"; exit 1; }

# zstd fixture: the zstd CLI, else compression.zstd; with neither this test FAILS.
mkdir -p "$FX/dsh/--w-dsh-task--/d1"
DSHF="$FX/dsh/--w-dsh-task--/d1/session.v4.jsonl.zstd"
if command -v zstd >/dev/null 2>&1; then
  zstd -q -c "$FX/dsh-plain/session.jsonl" > "$DSHF"
else
  "$PY" -I -c 'import sys; from compression import zstd; open(sys.argv[2],"wb").write(zstd.compress(open(sys.argv[1],"rb").read()))' \
    "$FX/dsh-plain/session.jsonl" "$DSHF" 2>/dev/null
fi
if [ -s "$DSHF" ]; then ok "zstd fixture built"; else bad "zstd fixture could not be built (need zstd CLI or compression.zstd)"; fi
rm -rf "$FX/dsh-plain"

# ---- 1 Claude counting -------------------------------------------------------
run --format json >"$TMP/full.json" 2>"$TMP/full.err"; rc=$?
[ "$rc" = 0 ] && ok "full run exits 0" || bad "full run rc=$rc"
chk "claude: m1 counted once at highest output; synthetic skipped; resumed repeat ignored; subagent merged under parent" "$TMP/full.json" \
  'tok(row("orch-main","worker","claude","opus-test"))==(150,1500,200,35) and row("orch-main","worker","claude","opus-test")["calls"]==2'
chk "claude: subagent call under parent task and role, own model row" "$TMP/full.json" \
  'tok(row("orch-main","worker","claude","sonnet-test"))==(10,100,0,4) and row("orch-main","worker","claude","sonnet-test")["sessions"]==1'
chk "claude: malformed and truncated lines are counted" "$TMP/full.json" 'd["summary"]["meta"]["claude"]["lines_skipped"]==2'
chk "claude: unreadable file counted, others read" "$TMP/full.json" \
  'd["summary"]["meta"]["claude"]["files_skipped"]==1 and d["summary"]["meta"]["claude"]["files_read"]==6'
grep -q "broken.jsonl" "$TMP/full.err" && ok "unreadable file named on stderr" || bad "unreadable file not named on stderr"
chk "claude: cwd kept in full" "$TMP/full.json" 'row("orch-main","worker","claude","opus-test")["cwds"]==["/w/orch-main"]'
chk "claude: wall time is last minus first counted call" "$TMP/full.json" \
  'sum(r["wall_seconds"] for r in d["rows"] if r["task"]=="orch-main")==223199'
chk "claude: pull request seen in pr-link" "$TMP/full.json" \
  'row("impl-task","worker","claude")["pull_requests"]==[{"repository":"o/r","number":7}]'

# ---- 2 Roles -------------------------------------------------------------------
chk "roles: a dispatch prompt beats an executed launch; worker; other; quote in the middle stays other" "$TMP/full.json" \
  'row("orch-main",agent="claude",model="opus-test")["role"]=="worker" and row("impl-task",agent="claude")["role"]=="worker" and row("misc",agent="claude")["role"]=="other"'
chk "roles: task is the last path component; same name in two parents groups into one row" "$TMP/full.json" \
  'row("misc",agent="claude")["sessions"]==2 and row("misc",agent="claude")["cwds"]==["/w/misc","/w2/misc"] and tok(row("misc",agent="claude"))==(8,80,0,3)'

# ---- 3 Codex ---------------------------------------------------------------------
chk "codex: only the last cumulative token_count, input net of cached, repeats and null info not counted as calls" "$TMP/full.json" \
  'tok(row("review-task",agent="codex"))==(400,200,0,50) and row("review-task",agent="codex")["calls"]==3'
chk "codex: effort from both field names, role worker, model read" "$TMP/full.json" \
  'row("review-task",agent="codex")["efforts"]==["high"] and row("review-b",agent="codex")["efforts"]==["low"] and row("review-b",agent="codex")["model"]=="gpt-test" and row("review-b",agent="codex")["role"]=="worker"'
chk "codex: two dispatch prompts give review_passes 2; other agents 0" "$TMP/full.json" \
  'row("review-task",agent="codex")["review_passes"]==2 and row("review-b",agent="codex")["review_passes"]==1 and row("impl-task",agent="claude")["review_passes"]==0'
chk "codex: wall time from first to last record" "$TMP/full.json" 'row("review-task",agent="codex")["wall_seconds"]==300'

# ---- 4 dsh -------------------------------------------------------------------------
chk "dsh: usage in data counted once, stream chunks ignored; worker; createdAt in ms" "$TMP/full.json" \
  'tok(row("dsh-task",agent="dsh"))==(1200,600,50,120) and row("dsh-task",agent="dsh")["calls"]==2 and row("dsh-task",agent="dsh")["role"]=="worker" and row("dsh-task",agent="dsh")["model"]=="dsh-model" and row("dsh-task",agent="dsh")["wall_seconds"]==90'
"$PY" -I -c 'import compression.zstd' 2>/dev/null; HAVE_PYZSTD=$?
if [ "$HAVE_PYZSTD" = 0 ]; then
  chk "dsh: compression.zstd path used when it imports" "$TMP/full.json" 'd["summary"]["meta"]["dsh"]["decoder"]=="compression.zstd"'
fi
blockpy() { # run with compression.zstd made unimportable; args after --
  HOME="$TMP/home" PATH="${BLOCK_PATH:-$PATH}" "$PYABS" -I -c '
import sys
sys.dont_write_bytecode = True
sys.modules["compression.zstd"] = None
sys.path.insert(0, sys.argv[1])
import token_ledger
sys.exit(token_ledger.main(sys.argv[2:]))' "$ROOT/tools" --claude-root "$FX/claude" --codex-root "$FX/codex" --dsh-root "$FX/dsh" "$@"
}
blockpy --format json >"$TMP/cli.json" 2>"$TMP/cli.err"; rc=$?
[ "$rc" = 0 ] && chk "dsh: zstd -dc path gives the same numbers" "$TMP/cli.json" \
  'tok(row("dsh-task",agent="dsh"))==(1200,600,50,120) and d["summary"]["meta"]["dsh"]["decoder"]=="zstd-cli"' || bad "dsh via zstd -dc: rc=$rc"
mkdir -p "$TMP/emptybin"
BLOCK_PATH="$TMP/emptybin" blockpy --format json >"$TMP/nozstd.json" 2>"$TMP/nozstd.err"; rc=$?
if [ "$rc" = 0 ] && grep -qi zstd "$TMP/nozstd.err"; then ok "dsh: without any zstd the logs are skipped, said on stderr"; else bad "no-zstd stderr/rc=$rc"; fi
chk "dsh: without any zstd the meta counts the skipped file and no dsh row exists" "$TMP/nozstd.json" \
  'd["summary"]["meta"]["dsh"]["files_skipped_no_zstd"]==1 and not [r for r in d["rows"] if r["agent"]=="dsh"] and any(r["agent"]=="claude" for r in d["rows"])'

# ---- 5 Date range ---------------------------------------------------------------------
run --format json --since 2026-11-12 --until 2026-11-12 >"$TMP/day.json" 2>/dev/null
chk "range: one UTC day includes 23:59:59, excludes 00:00:00 next day and the day before" "$TMP/day.json" \
  'tok(row("orch-main","worker","claude","opus-test"))==(50,500,0,5) and tok(row("impl-task",agent="claude"))==(20,200,100,50) and not [r for r in d["rows"] if r["task"]=="misc"]'
chk "range: codex and dsh sessions by their start day" "$TMP/day.json" \
  'row("review-task",agent="codex") and row("dsh-task",agent="dsh")'
run --format json --until 2026-11-11 >"$TMP/early.json" 2>/dev/null
chk "range: --until alone keeps only earlier calls" "$TMP/early.json" \
  '[r["task"] for r in d["rows"]]==["orch-main"] and tok(d["rows"][0])==(100,1000,200,30)'
run --format json --since 2026-11-13 >"$TMP/late.json" 2>/dev/null
chk "range: --since alone keeps the later day" "$TMP/late.json" \
  'sorted(r["task"] for r in d["rows"])==["misc"]'

# ---- 6 Summary ---------------------------------------------------------------------------
chk "summary: Claude token shares, total and per kind" "$TMP/full.json" '(s:=d["summary"]["token_share_pct"]["claude"]) and
s["total"]=={"orchestrator":0.0,"worker":96.3,"unknown":0.0,"other":3.7} and
s["input"]=={"orchestrator":0.0,"worker":95.7,"unknown":0.0,"other":4.3} and
s["cache_read"]=={"orchestrator":0.0,"worker":95.7,"unknown":0.0,"other":4.3} and
s["cache_creation"]=={"orchestrator":0.0,"worker":100.0,"unknown":0.0,"other":0.0} and
s["output"]=={"orchestrator":0.0,"worker":96.7,"unknown":0.0,"other":3.3}'
chk "summary: shares over all agents" "$TMP/full.json" '(s:=d["summary"]["token_share_pct"]["all"]) and
s["total"]=={"orchestrator":0.0,"worker":98.2,"unknown":0.0,"other":1.8} and
s["input"]=={"orchestrator":0.0,"worker":99.6,"unknown":0.0,"other":0.4} and
s["output"]=={"orchestrator":0.0,"worker":98.9,"unknown":0.0,"other":1.1}'
chk "summary: cost estimate shares from the last cost-state of each session, labelled" "$TMP/full.json" '(c:=d["summary"]["cost_estimate"]) and
c["label"]=="Claude Code estimate, not a bill" and c["usd"]=={"orchestrator":0.0,"worker":4.0,"unknown":0.0,"other":2.0} and
c["share_pct"]=={"orchestrator":0.0,"worker":66.7,"unknown":0.0,"other":33.3} and c["sessions_counted"]==4'
chk "summary: median context per call, Claude, per role" "$TMP/full.json" \
  'd["summary"]["median_context_per_call"]=={"orchestrator":None,"worker":435,"unknown":None,"other":44}'
chk "summary: cost counts only sessions with a counted call in range" "$TMP/day.json" \
  'd["summary"]["cost_estimate"]["usd"]=={"orchestrator":0.0,"worker":4.0,"unknown":0.0,"other":0.0} and d["summary"]["cost_estimate"]["sessions_counted"]==2'
run >"$TMP/full.txt" 2>/dev/null
grep -qF "$LABEL" "$TMP/full.txt" && ok "text: cost-estimate label present" || bad "text: label missing"
grep -qF "orchestrator 0.0%  worker 96.3%  unknown 0.0%  other 3.7%" "$TMP/full.txt" && ok "text: Claude total share line" || bad "text: share line missing"
grep -qF "orchestrator 0.0%  worker 98.2%  unknown 0.0%  other 1.8%" "$TMP/full.txt" && ok "text: all-agents total share line" || bad "text: all share line missing"

# ---- 7 Orca overlay ------------------------------------------------------------------------
cat > "$TMP/orca-stub" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG:?}"
case "$*" in
  "orchestration run-list "*)  echo '{"result":{"runs":[{"id":"run_T1","objective":"o"}]}}' ;;
  "orchestration worker-list "*) echo '{"result":{"workers":[{"dispatchId":"ctx_1","taskId":"task_T1","state":"done","workspace":"ws-1","host":"local"}]}}' ;;
  "orchestration task-list "*) echo '{"result":{"tasks":[{"id":"task_T1","status":"done","title":"Title T1"}]}}' ;;
  "worktree list "*) echo '{"result":{"worktrees":[{"id":"ws-1","path":"/w/impl-task"}]}}' ;;
  *) exit 4 ;;
esac
EOF
chmod +x "$TMP/orca-stub"
printf '#!/usr/bin/env bash\nexit 3\n' > "$TMP/orca-fail"; chmod +x "$TMP/orca-fail"
printf '#!/usr/bin/env bash\necho "not json"\n' > "$TMP/orca-junk"; chmod +x "$TMP/orca-junk"
export STUB_LOG="$TMP/stub.log"; : > "$STUB_LOG"
run --format json --orca-bin "$TMP/orca-stub" >"$TMP/orca.json" 2>"$TMP/orca.err"; rc=$?
[ "$rc" = 0 ] && ok "orca stub: exit 0" || bad "orca stub rc=$rc"
chk "orca: rows carry run id and Orca task title via the worktree path" "$TMP/orca.json" \
  'row("impl-task",agent="claude")["orca"]==[{"run_id":"run_T1","task_title":"Title T1"}] and row("misc",agent="claude")["orca"]==[]'
if [ -s "$STUB_LOG" ] && ! grep -qv -- '--environment local' "$STUB_LOG"; then ok "orca: every call passes --environment local"; else bad "orca: --environment local missing: $(head -2 "$STUB_LOG")"; fi
: > "$STUB_LOG"
ORCA_CLI_COMMAND="$TMP/orca-stub" run --format json >"$TMP/orca-env.json" 2>/dev/null
chk "orca: default binary is \$ORCA_CLI_COMMAND" "$TMP/orca-env.json" 'row("impl-task",agent="claude")["orca"][0]["run_id"]=="run_T1"'
: > "$STUB_LOG"
run --format json --orca-bin "$TMP/orca-stub" --no-orca >"$TMP/noorca.json" 2>/dev/null; rc=$?
[ "$rc" = 0 ] && [ ! -s "$STUB_LOG" ] && chk "orca: --no-orca makes no Orca call and omits the overlay" "$TMP/noorca.json" 'row("impl-task",agent="claude")["orca"]==[]' || bad "--no-orca rc=$rc log=$(head -1 "$STUB_LOG")"
for stub in "$TMP/no-such-bin" "$TMP/orca-fail" "$TMP/orca-junk"; do
  name="$(basename "$stub")"
  run --format json --orca --orca-bin "$stub" >"$TMP/o-$name.json" 2>"$TMP/o-$name.err"; rc=$?
  lines="$(grep -c '^orca: ' "$TMP/o-$name.err")"
  if [ "$rc" = 0 ] && [ "$lines" = 1 ]; then ok "orca $name: one 'orca: ' stderr line, exit 0"; else bad "orca $name: rc=$rc orca lines=$lines"; fi
  chk "orca $name: ledger still printed" "$TMP/o-$name.json" 'len(d["rows"])==7'
done

# ---- 8 Read-only ------------------------------------------------------------------------------
snap() { (cd "$FX" && find . \( -type f -o -type l \) -printf '%p %s %T@\n' | sort; find . -type f -exec sha256sum {} + | sort; find . | sort); }
snap > "$TMP/before.txt"
run --format json >/dev/null 2>&1; run >/dev/null 2>&1; blockpy >/dev/null 2>&1
snap > "$TMP/after.txt"
cmp -s "$TMP/before.txt" "$TMP/after.txt" && ok "read-only: fixture tree identical after runs" || bad "read-only: fixture tree changed"

# ---- 9 No bodies ---------------------------------------------------------------------------------
leak=0
for args in "--format json" "--format text" "--format json --by session" "--format text --by session"; do
  # shellcheck disable=SC2086
  run $args >"$TMP/nb.out" 2>"$TMP/nb.err"
  grep -q "$SENT" "$TMP/nb.out" "$TMP/nb.err" && leak=1
done
run --format json --orca-bin "$TMP/orca-stub" >"$TMP/nb.out" 2>"$TMP/nb.err"; grep -q "$SENT" "$TMP/nb.out" "$TMP/nb.err" && leak=1
blockpy --format json >"$TMP/nb.out" 2>"$TMP/nb.err"; grep -q "$SENT" "$TMP/nb.out" "$TMP/nb.err" && leak=1
[ "$leak" = 0 ] && ok "no bodies: sentinel absent from every output" || bad "no bodies: sentinel leaked"
grep -q "$SENT" "$FX/claude/-p1/sess-orch.jsonl" && ok "no bodies: sentinel is present in the fixtures (test is live)" || bad "sentinel missing from fixtures"

# ---- 10 JSON shape, filters, arguments ----------------------------------------------------------------
chk "json: documented keys" "$TMP/full.json" '
set(d)=={"rows","summary","query"} and
set(row("impl-task",agent="claude"))>={"task","role","agent","model","cwds","tokens","calls","sessions","review_passes","wall_seconds","pull_requests","orca"} and
set(row("impl-task",agent="claude")["tokens"])=={"input","cache_read","cache_creation","output"} and
set(d["summary"])>={"token_share_pct","cost_estimate","median_context_per_call","meta"} and
set(d["summary"]["meta"])=={"claude","codex","dsh"} and d["query"]["by"]=="task"'
run --format json --by session >"$TMP/bysession.json" 2>/dev/null
chk "json: --by session gives one row per session, model and role" "$TMP/bysession.json" \
  'len(d["rows"])==8 and all("session" in r for r in d["rows"]) and len([r for r in d["rows"] if r["task"]=="misc"])==2'
chk "json: --by task default has 7 rows" "$TMP/full.json" 'len(d["rows"])==7 and "session" not in d["rows"][0]'
run --format json --task misc >"$TMP/task.json" 2>/dev/null
chk "--task keeps only that task, summary follows" "$TMP/task.json" \
  '[r["task"] for r in d["rows"]]==["misc"] and d["summary"]["token_share_pct"]["claude"]["total"]=={"orchestrator":0.0,"worker":0.0,"unknown":0.0,"other":100.0}'
run --format json --task misc --task dsh-task >"$TMP/task2.json" 2>/dev/null
chk "--task is repeatable" "$TMP/task2.json" 'sorted(r["task"] for r in d["rows"])==["dsh-task","misc"]'
run --format json --task nope >"$TMP/task0.json" 2>/dev/null; rc=$?
[ "$rc" = 0 ] && chk "--task with no match: empty rows, exit 0" "$TMP/task0.json" 'd["rows"]==[]' || bad "--task nope rc=$rc"
HOME="$TMP/home" "$PY" -I "$LEDGER" --claude-root "$TMP/missing-root" --codex-root "$FX/codex" --dsh-root "$TMP/missing-dsh" --format json >"$TMP/miss.json" 2>"$TMP/miss.err"; rc=$?
[ "$rc" = 0 ] && grep -q "missing-root" "$TMP/miss.err" && grep -q "missing-dsh" "$TMP/miss.err" && chk "missing roots: skipped with a stderr note, exit 0" "$TMP/miss.json" \
  'sorted(r["task"] for r in d["rows"])==["review-b","review-task"]' || bad "missing roots rc=$rc"
for badarg in "--since 2026-13-45" "--until garbage" "--since 2026-11-12 --until 2026-11-01" "--by nope" "--format xml" "--bogus"; do
  # shellcheck disable=SC2086
  run $badarg >/dev/null 2>"$TMP/bad.err"; rc=$?
  [ "$rc" = 2 ] && ok "bad argument '$badarg' exits 2" || bad "bad argument '$badarg' rc=$rc"
done
run --help >"$TMP/help.txt" 2>&1; rc=$?
if [ "$rc" = 0 ] && grep -qi "per call" "$TMP/help.txt" && grep -qi "per session" "$TMP/help.txt" && grep -qi "cached_input_tokens" "$TMP/help.txt"; then ok "help states the date-filter granularity and the Codex token mapping"; else bad "help text incomplete rc=$rc"; fi

# ---- 11 Codex model switch and executed launches (second fixture tree) --------------------------
# A separate tree, so the fixtures and expected numbers of sections 1 to 10 stay as they are.
FX2="$TMP/fx2"
cat > "$TMP/gen2.py" <<'EOF'
import json, os, sys, datetime as dt
FX = sys.argv[1]
MARK = "You are working inside Orca, a multi-agent IDE. You are a dispatched worker. "
LAUNCH = "orca orchestration worker-start --agent codex --spec brief.md"
ARRAY = "cmd=(orca orchestration worker-start --agent codex)"

def write(path, lines):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.writelines(json.dumps(ln) + "\n" for ln in lines)

# Each role case: (task, dispatched?, tool kind, text). "shell" is the source's shell tool call;
# "other" is a non-shell tool whose arguments contain the text.
CASES = [
    ("launch", False, "shell", LAUNCH),
    ("grep-worker", True, "shell", 'rg -n "orchestration worker-start" docs'),
    ("help", False, "shell", "orca orchestration worker-start --help"),
    ("cd-launch", False, "shell", "cd dir && " + LAUNCH),
    ("non-shell", False, "other", LAUNCH),
    ("unbalanced", False, "shell", LAUNCH + ' --title "unbalanced'),
    # The re-review's two mentions, in a dispatched session: the session stays a worker.
    ("rev-comment", True, "shell", "# Example only; orca orchestration worker-start --agent codex\nprintf ok"),
    ("rev-quoted-semi", True, "shell", 'printf "%s\\n" ";" orca orchestration worker-start --agent codex'),
    # Correction cycle 3. Role order: a dispatched session stays a worker, even when it really launches.
    ("disp-launch", True, "shell", LAUNCH),
    # The review's unexecuted array, dispatched and not; then the array really run.
    ("disp-array", True, "shell", ARRAY + "\nprintf '%s\\n' \"${cmd[@]}\""),
    ("array-only", False, "shell", ARRAY + "\nprintf '%s\\n' \"${cmd[@]}\""),
    ("array-run", False, "shell", ARRAY + '\n"${cmd[@]}"'),
    # A function holding the launch: defined only, then defined and called.
    ("func-only", False, "shell", "start() { " + LAUNCH + "; }\necho ready"),
    ("func-called", False, "shell", "start() { " + LAUNCH + "; }\necho ready\nstart"),
    # The last review's blocker: a prefix assignment to a function, and a loop variable.
    ("prefix-func", False, "shell", 'f() { "$ORCA" orchestration worker-start; }\nORCA=echo f'),
    ("loop-var", False, "shell", 'for ORCA in echo; do "$ORCA" orchestration worker-start; done'),
    # A plain launch in one call and an unclear one in another: the plain launch decides.
    ("plain-and-unclear", False, "shell2", (ARRAY, LAUNCH)),
]
CLAUDE_ONLY = [
    ("env-launch", False, "shell", "ORCA_X=1 /opt/bin/orca-dev orchestration worker-start --agent dsh"),
    ("quoted-args", False, "shell", "echo 'orca orchestration worker-start'; git commit -m \"orca orchestration worker-start\" && grep -r 'orca orchestration worker-start' ."),
    ("heredoc-body", False, "shell", "cat > brief.sh <<'EOF'\n" + LAUNCH + "\nEOF\nchmod +x brief.sh"),
    ("heredoc-then-launch", False, "shell", "cat > note.txt <<EOF\ndon't stop\nEOF\n" + LAUNCH),
    ("continued-launch", False, "shell", "orca orchestration \\\n  worker-start --agent codex"),
    ("comment-only", False, "shell", "# " + LAUNCH + "\nls"),
    ("pipe-launch", False, "shell", "true | " + LAUNCH + " --json 2>&1"),
    # The Orca CLI named through a shell variable (this repository's own scripts use ORCA_CLI_COMMAND).
    ("var-launch", False, "shell", '"$ORCA_CLI_COMMAND" orchestration worker-start --agent codex'),
    ("braced-var-launch", False, "shell", 'ls .agents; "${ORCA_CLI_COMMAND:-orca}" orchestration worker-start --agent codex'),
    ("bare-var-launch", False, "shell", "cd dir && $orca_bin orchestration worker-start --agent dsh"),
    ("other-var", False, "shell", '"$EDITOR" orchestration worker-start --agent codex'),
    ("var-help", False, "shell", "$ORCA orchestration worker-start --help"),
    ("var-grep", False, "shell", 'rg -n "$ORCA_CLI_COMMAND orchestration worker-start" docs'),
    ("var-suffix", False, "shell", '"$ORCA_HOME/bin/tool" orchestration worker-start --agent codex'),
]

# ---- Claude: tool_use name Bash, input.command ----
def claude(task, dispatched, kind, text):
    cwd, sid = "/v/claude-" + task, "c-" + task
    texts = text if kind == "shell2" else (text,)
    tools = [{"type": "tool_use", "name": "Bash", "input": {"command": t, "description": "d"}} for t in texts] \
        if kind != "other" else [{"type": "tool_use", "name": "Write", "input": {"file_path": "/v/x.md", "content": text}}]
    lines = [{"type": "user", "timestamp": "2026-11-20T10:00:00Z", "cwd": cwd, "sessionId": sid,
              "message": {"role": "user", "content": [{"type": "text", "text": (MARK if dispatched else "hi ") + "go"}]}},
             {"type": "assistant", "timestamp": "2026-11-20T10:01:00Z", "cwd": cwd, "sessionId": sid,
              "message": {"id": "m-" + task, "model": "opus-test", "role": "assistant", "content": tools,
                          "usage": {"input_tokens": 1, "cache_read_input_tokens": 0,
                                    "cache_creation_input_tokens": 0, "output_tokens": 1}}}]
    if kind == "other":  # a search tool with the phrase as its pattern, too
        lines.append({"type": "assistant", "timestamp": "2026-11-20T10:02:00Z", "cwd": cwd, "sessionId": sid,
                      "message": {"id": "m2-" + task, "model": "opus-test", "role": "assistant",
                                  "content": [{"type": "tool_use", "name": "Grep", "input": {"pattern": text}}]}})
    write(FX + "/claude/-v/" + sid + ".jsonl", lines)

# ---- Codex: event_msg item_completed, item CommandExecution, command [shell, -lc, script] ----
def cx(ts, typ, payload):
    return {"timestamp": ts, "type": typ, "payload": payload}
def tc(ts, i, cached, o):
    t = {"input_tokens": i, "cached_input_tokens": cached, "cache_write_input_tokens": 0,
         "output_tokens": o, "reasoning_output_tokens": 0, "total_tokens": i + o}
    return cx(ts, "event_msg", {"type": "token_count", "info": {"total_token_usage": t, "last_token_usage": t}})
def codex_file(name, cwd, body):
    write(FX + "/codex/2026/11/20/rollout-" + name + ".jsonl",
          [cx("2026-11-20T10:00:00Z", "session_meta", {"id": name, "timestamp": "2026-11-20T10:00:00Z", "cwd": cwd})] + body)
def codex(task, dispatched, kind, text):
    body = [cx("2026-11-20T10:00:01Z", "turn_context", {"model": "gpt-test"})]
    if dispatched:
        body.append(cx("2026-11-20T10:00:02Z", "response_item", {"type": "message", "role": "user",
                    "content": [{"type": "input_text", "text": MARK + "go"}]}))
    if kind != "other":
        for n, script in enumerate(text if kind == "shell2" else (text,)):
            body.append(cx("2026-11-20T10:00:03Z", "event_msg", {"type": "item_completed", "item": {
                "type": "CommandExecution", "id": "i%d" % n, "command": ["/bin/bash", "-lc", script], "cwd": "/v",
                "exit_code": 0, "status": "completed", "source": "s", "aggregated_output": ""}}))
    else:
        body.append(cx("2026-11-20T10:00:03Z", "response_item", {"type": "custom_tool_call", "name": "apply_patch",
                    "input": "*** Begin Patch\n+" + text}))
        body.append(cx("2026-11-20T10:00:04Z", "response_item", {"type": "custom_tool_call", "name": "exec",
                    "input": "await tools.exec_command({cmd: " + json.dumps(text) + "})"}))
    body.append(tc("2026-11-20T10:01:00Z", 10, 0, 1))
    codex_file(task, "/v/codex-" + task, body)

# ---- dsh: tool/call name bash, arguments a JSON string with command ----
t0 = int(dt.datetime(2026, 11, 20, 10, tzinfo=dt.timezone.utc).timestamp() * 1000)
def dsh(task, dispatched, kind, text):
    calls = [("bash", {"command": t, "description": "d"}) for t in (text if kind == "shell2" else (text,))] \
        if kind != "other" else [("write", {"file_path": "/v/x.md", "content": text})]
    lines = [{"type": "session", "version": 4, "id": task, "createdAt": t0, "cwd": "/v/dsh-" + task},
             {"type": "user/message", "seq": 1, "time": t0 + 1000, "data": {"role": "user",
              "content": [{"type": "text", "text": (MARK if dispatched else "hi ") + "go"}]}}]
    lines += [{"type": "tool/call", "seq": 2, "time": t0 + 2000, "data": {"callId": "c%d" % n,
               "name": name, "arguments": json.dumps(args)}} for n, (name, args) in enumerate(calls)]
    lines += [
             {"type": "assistant/message", "seq": 3, "time": t0 + 3000, "data": {
              "message": {"role": "assistant", "content": [], "source": {"model": "dsh-model"}},
              "usage": {"inputTokens": 1, "outputTokens": 1, "cacheReadTokens": 0, "cacheWriteTokens": 0}}}]
    write(FX + "/dsh-plain/" + task + ".jsonl", lines)

for case in CASES + CLAUDE_ONLY:
    claude(*case)
for case in CASES:
    codex(*case)
    dsh(*case)

# ---- Codex model switch ----
def ctx(ts, model):
    return cx(ts, "turn_context", {"model": model})
# A at 100/10, a repeat of that total after the switch to B, B at 300/30, then a final switch to C with no usage.
codex_file("switch", "/v/cx-switch", [
    ctx("2026-11-20T11:00:01Z", "model-a"), tc("2026-11-20T11:01:00Z", 100, 0, 10),
    ctx("2026-11-20T11:02:00Z", "model-b"), tc("2026-11-20T11:02:01Z", 100, 0, 10),
    tc("2026-11-20T11:03:00Z", 300, 0, 30),
    ctx("2026-11-20T11:04:00Z", "model-c"),
])
# With cached input: the per-model rows must add up to the mapping of the last cumulative record.
codex_file("cached", "/v/cx-cached", [
    ctx("2026-11-20T12:00:01Z", "model-a"), tc("2026-11-20T12:01:00Z", 100, 40, 10),
    ctx("2026-11-20T12:02:00Z", "model-b"), tc("2026-11-20T12:03:00Z", 300, 100, 30),
])
# A cumulative counter that goes down (not seen in real logs): no negative count, counted in meta.
codex_file("decrease", "/v/cx-decrease", [
    ctx("2026-11-20T13:00:01Z", "model-a"), tc("2026-11-20T13:01:00Z", 300, 0, 30),
    tc("2026-11-20T13:02:00Z", 200, 0, 40),
])
# Started the day before the range: all of its models drop out together.
write(FX + "/codex/2026/11/19/rollout-early.jsonl", [
    cx("2026-11-19T10:00:00Z", "session_meta", {"id": "early", "timestamp": "2026-11-19T10:00:00Z", "cwd": "/v/cx-early"}),
    ctx("2026-11-19T10:00:01Z", "model-a"), tc("2026-11-19T10:01:00Z", 10, 0, 1),
    ctx("2026-11-20T10:00:01Z", "model-b"), tc("2026-11-20T10:01:00Z", 30, 0, 3),
])
EOF
"$PY" -I "$TMP/gen2.py" "$FX2" || { bad "fixture generation (second tree)"; exit 1; }
for plain in "$FX2"/dsh-plain/*.jsonl; do
  name="$(basename "$plain" .jsonl)"; mkdir -p "$FX2/dsh/--v-$name--/$name"
  out="$FX2/dsh/--v-$name--/$name/session.v4.jsonl.zstd"
  if command -v zstd >/dev/null 2>&1; then zstd -q -c "$plain" > "$out"
  else "$PY" -I -c 'import sys; from compression import zstd; open(sys.argv[2],"wb").write(zstd.compress(open(sys.argv[1],"rb").read()))' "$plain" "$out" 2>/dev/null; fi
done
rm -rf "$FX2/dsh-plain"
run2() {
  HOME="$TMP/home" "$PY" -I "$LEDGER" --claude-root "$FX2/claude" --codex-root "$FX2/codex" \
    --dsh-root "$FX2/dsh" --no-orca "$@"
}
run2 --format json >"$TMP/fx2.json" 2>"$TMP/fx2.err"; rc=$?
[ "$rc" = 0 ] && ok "second tree: run exits 0" || bad "second tree: rc=$rc"

chk "codex switch: model A keeps its 100/10 and one call" "$TMP/fx2.json" \
  'tok(row("cx-switch",model="model-a"))==(100,0,0,10) and row("cx-switch",model="model-a")["calls"]==1'
chk "codex switch: model B gets only the growth after the switch, 200/20, one call" "$TMP/fx2.json" \
  'tok(row("cx-switch",model="model-b"))==(200,0,0,20) and row("cx-switch",model="model-b")["calls"]==1'
chk "codex switch: a final turn_context without later usage creates no row" "$TMP/fx2.json" \
  'not [r for r in d["rows"] if r["model"]=="model-c"] and len([r for r in d["rows"] if r["task"]=="cx-switch"])==2'
chk "codex switch: an identical token_count repeated across the switch is no call and moves no tokens" "$TMP/fx2.json" \
  'sum(r["calls"] for r in d["rows"] if r["task"]=="cx-switch")==2 and tuple(map(sum, zip(*[tok(r) for r in d["rows"] if r["task"]=="cx-switch"])))==(300,0,0,30)'
chk "codex switch: per-model rows with cached input add up to the mapped last record" "$TMP/fx2.json" \
  'tok(row("cx-cached",model="model-a"))==(60,40,0,10) and tok(row("cx-cached",model="model-b"))==(140,60,0,20)'
chk "codex: a decreasing cumulative counter gives no negative count and is counted in meta" "$TMP/fx2.json" \
  'tok(row("cx-decrease",agent="codex"))==(300,0,0,40) and row("cx-decrease",agent="codex")["calls"]==2 and d["summary"]["meta"]["codex"]["counter_decreases"]==1 and all(v>=0 for r in d["rows"] for v in tok(r))'
chk "codex switch: real fixture has no counter decrease elsewhere" "$TMP/full.json" 'd["summary"]["meta"]["codex"]["counter_decreases"]==0'
run2 --format json --since 2026-11-20 --until 2026-11-20 >"$TMP/fx2day.json" 2>/dev/null
chk "codex switch: a session is filtered by its start day for every model" "$TMP/fx2day.json" \
  'not [r for r in d["rows"] if r["task"]=="cx-early"] and len([r for r in d["rows"] if r["task"]=="cx-switch"])==2'
chk "codex switch: without a filter the early session has both models" "$TMP/fx2.json" \
  'tok(row("cx-early",model="model-a"))==(10,0,0,1) and tok(row("cx-early",model="model-b"))==(20,0,0,2)'

roles() { # roles SOURCE "task role" ...
  src="$1"; shift
  for spec in "$@"; do
    set -- $spec
    chk "roles $src: $1 is $2" "$TMP/fx2.json" "row(\"$src-$1\")[\"role\"]==\"$2\""
  done
}
for src in claude codex dsh; do
  roles "$src" "launch orchestrator" "grep-worker worker" "help other" "cd-launch orchestrator" \
    "non-shell other" "unbalanced unknown" "rev-comment worker" "rev-quoted-semi worker" \
    "disp-launch worker" "disp-array worker" "array-only unknown" "array-run unknown" \
    "func-only unknown" "func-called unknown" "prefix-func unknown" "loop-var unknown" \
    "plain-and-unclear orchestrator"
done
roles claude "env-launch orchestrator" "quoted-args other" "heredoc-body unknown" \
  "heredoc-then-launch unknown" "continued-launch orchestrator" "comment-only other" "pipe-launch orchestrator"
roles claude "var-launch orchestrator" "braced-var-launch orchestrator" "bare-var-launch orchestrator" \
  "other-var other" "var-help other" "var-grep other" "var-suffix other"
grep -qi "shell variable" "$TMP/help.txt" && ok "help states the shell-variable launch rule" || bad "help: shell-variable launch rule not described"
grep -qi "simple command" "$TMP/help.txt" && grep -qi "here-document" "$TMP/help.txt" && grep -qi "counter_decreases" "$TMP/help.txt" \
  && ok "help states the executed-launch rule and the per-model Codex split" || bad "help: role rule or Codex split not described"

# ---- 12 Launch reader table (launch_status called directly) -----------------------------------
# One check per row: (expected, name, script). expected is "launch", "unclear" or None, per the
# Launch rule in --help; the comments name the rule a row covers.
cat > "$TMP/scan_rows.py" <<'EOF'
L = "orca orchestration worker-start --agent codex"
V = '"$ORCA_CLI_COMMAND" orchestration worker-start --agent codex'
ROWS = [
    # Plain launches.
    ("launch", "plain launch", L),
    ("launch", "launch after cd &&", "cd dir && " + L),
    ("launch", "launch in a pipeline", "true | " + L + " --json"),
    ("launch", "background launch", L + " &"),
    ("launch", "launch after ||", "false || " + L),
    ("launch", "launch on the second line", "ls\n" + L),
    ("launch", "prefix assignment before the program", "X=1 " + L),
    ("launch", "path to orca-dev", "/opt/bin/orca-dev orchestration worker-start"),
    ("launch", "orca-ide", "orca-ide orchestration worker-start"),
    ("launch", "quoted program word", '"orca" orchestration worker-start'),
    ("launch", "backslash-newline inside the launch", "orca orchestration \\\n  worker-start"),
    ("launch", "redirections after the launch", L + " >/dev/null 2>&1"),
    ("launch", "redirection before the launch", ">/dev/null " + L),
    ("launch", "fd redirection before the launch", "2>/dev/null " + L),
    ("launch", "quoted arguments with operators", L + ' --spec "a; b | c" --title \'x && y\''),
    ("launch", "comment after the launch", L + " # start it"),
    ("launch", "comment with an apostrophe, launch next line", "ls # don't\n" + L),
    ("launch", "a#b is a word, not a comment", "echo a#b; " + L),
    ("launch", "Orca variable in double quotes", V),
    ("launch", "Orca variable unquoted", "$ORCA_CLI_COMMAND orchestration worker-start"),
    ("launch", "braced Orca variable", '"${ORCA_CLI_COMMAND}" orchestration worker-start'),
    ("launch", "braced Orca variable, default orca", '"${ORCA_CLI_COMMAND:-orca}" orchestration worker-start'),
    ("launch", "braced Orca variable, empty default", '"${ORCA_CLI_COMMAND:-}" orchestration worker-start'),
    ("launch", "braced Orca variable, default a path to orca", '"${ORCA_CLI_COMMAND:-/usr/bin/orca}" orchestration worker-start'),
    (None, "worker-start spelled with a quote inside the word", 'orca orchestration worker"-"start'),
    ("launch", "lower-case orca variable", "$orca_bin orchestration worker-start"),
    ("launch", "an unrelated assignment before a variable launch", "x=1; " + V),
    ("unclear", "declare after a literal launch (anywhere counts)", L + "; declare x=1"),
    ("launch", "printf without -v before the launch", 'printf "%s\\n" hi; ' + L),
    ("launch", "expansion in an argument of another command", 'echo "$HOME"; ' + L),
    ("launch", "set -euo pipefail before the launch", "set -euo pipefail; " + L),
    # Mentions: not a launch.
    (None, "no worker-start at all", "ls -la"),
    (None, "echo of the launch", "echo " + L),
    (None, "rg for the launch words", 'rg -n "orchestration worker-start" docs'),
    (None, "launch words in a commit message", 'git commit -m "' + L + '"'),
    (None, "single-quoted launch text as an assignment", "x='" + L + "'"),
    (None, "comment holding the launch", "# " + L + "\nls"),
    (None, "comment holding a semicolon", "# Example only; " + L + "\nprintf ok"),
    (None, "quoted semicolon argument", 'printf "%s\\n" ";" ' + L),
    (None, "--help", L + " --help"),
    (None, "-h", L + " -h"),
    (None, "another subcommand", "orca orchestration worker-list"),
    (None, "single-quoted variable is a literal program", "'$ORCA_CLI_COMMAND' orchestration worker-start"),
    (None, "variable with another name", '"$EDITOR" orchestration worker-start'),
    (None, "variable only part of the program word", '"$ORCA_HOME/bin/tool" orchestration worker-start'),
    (None, "program named like orca", "orcax orchestration worker-start"),
    # Unclear: syntax the reader does not follow.
    ("unclear", "unterminated double quote", L + ' --title "x'),
    ("unclear", "unterminated single quote", L + " --title 'x"),
    ("unclear", "command substitution", 'x="$(' + L + ')"'),
    ("unclear", "backticks", "x=`" + L + "`"),
    ("unclear", "here-document holding the launch", "cat > b.sh <<'EOF'\n" + L + "\nEOF"),
    ("unclear", "here-document, then a launch", "cat <<EOF\nx\nEOF\n" + L),
    ("unclear", "here-string", L + " <<< x"),
    ("unclear", "process substitution", "diff <(" + L + ") x"),
    ("unclear", "ANSI-C quote", "echo $'a'; " + L),
    ("unclear", "subshell", "(" + L + ")"),
    ("unclear", "array value", "cmd=(" + L + ")\n\"${cmd[@]}\""),
    ("unclear", "array value, printed only", "cmd=(" + L + ")\nprintf '%s\\n' \"${cmd[@]}\""),
    ("unclear", "function defined only", "start() { " + L + "; }"),
    ("unclear", "function keyword", "function start { " + L + "; }\nstart"),
    ("unclear", "arithmetic", "(( 1 )) && " + L),
    ("unclear", "if", "if true; then " + L + "; fi"),
    ("unclear", "for loop", "for i in 1; do " + L + "; done"),
    ("unclear", "while loop", "while false; do " + L + "; done"),
    ("unclear", "case", "case x in x) " + L + " ;; esac"),
    ("unclear", "brace group", "{ " + L + "; }"),
    ("unclear", "[[ ]]", "[[ -n x ]] && " + L),
    ("unclear", "negation", "! " + L),
    ("unclear", "time", "time " + L),
    ("unclear", "eval", "eval '" + L + "'"),
    ("unclear", "source before a launch", ". ./env.sh; " + L),
    ("unclear", "alias before a launch", "alias orca=echo; " + L),
    ("unclear", "exec", "exec " + L),
    ("unclear", "command builtin", "command " + L),
    ("unclear", "set -n", "set -n; " + L),
    ("unclear", "set -o noexec", "set -o noexec; " + L),
    ("unclear", "shopt expand_aliases", "shopt -s expand_aliases; " + L),
    ("unclear", "env wrapper", "env X=1 " + L),
    ("unclear", "timeout wrapper", "timeout 60 " + L),
    ("unclear", "sudo wrapper", "sudo -u x " + L),
    ("unclear", "nested shell", "bash -c '" + L + "'"),
    ("unclear", "case terminator operator", "x ;; " + L),
    # Unclear: the script may set the variable the launch runs (the last review's blocker).
    ("unclear", "function with a prefix assignment", 'f() { "$ORCA" orchestration worker-start; }\nORCA=echo f'),
    ("unclear", "loop variable", 'for ORCA in echo; do "$ORCA" orchestration worker-start; done'),
    ("unclear", "prefix assignment to the variable", 'ORCA=echo "$ORCA" orchestration worker-start'),
    ("unclear", "earlier assignment to the variable", 'ORCA_CLI_COMMAND=echo\n' + V),
    ("unclear", "export of the variable", 'export ORCA_CLI_COMMAND=echo; ' + V),
    ("unclear", "read into the variable", 'read ORCA_CLI_COMMAND < f; ' + V),
    ("unclear", "printf -v into the variable", 'printf -v ORCA_CLI_COMMAND echo; ' + V),
    ("unclear", "nameref to the variable", 'declare -n r=ORCA_CLI_COMMAND; r=echo; ' + V),
    ("unclear", "declare of another name", 'declare -n r=x; ' + V),
    ("unclear", "unset of the variable", 'unset ORCA_CLI_COMMAND; ' + V),
    # Review of 2345da1: seven forms the reader read as a launch that bash does not run.
    ("unclear", "assignment in a redirection target", ': > "${ORCA:=echo}"; "$ORCA" orchestration worker-start'),
    ("unclear", "assignment in the launch's own redirection", '"$ORCA" orchestration worker-start > "${ORCA:=x}"'),
    (None, "quoted NAME=value is the program", '"X=1" ' + L),
    (None, "escaped = makes NAME=value the program", "X\\=1 " + L),
    ("unclear", "brace expansion in the program", "./{a,b}/orca orchestration worker-start"),
    ("unclear", "glob in the program", "./*/orca orchestration worker-start"),
    ("unclear", "brace expansion in an argument", L + " {--help,x}"),
    ("unclear", "tilde in the launch", "~/bin/orca orchestration worker-start"),
    ("unclear", "IFS set before an unquoted variable launch", "IFS=c; ${ORCA:-orca} orchestration worker-start"),
    ("unclear", "IFS prefix before an unquoted argument", 'IFS=- orca orchestration worker-start $S'),
    ("unclear", "operator before the first command", "&& " + L),
    ("unclear", "redirection without a target at the end", L + " >"),
    ("unclear", "redirection without a target before ;", "> ; " + L),
    ("unclear", "list ends after &&", L + " &&"),
    ("unclear", "two separators", "ls ; ; " + L),
    (None, "carriage return inside the program word", "orca\rorchestration worker-start"),
    ("unclear", "carriage return in a launch word (CRLF line)", L + "\r\n"),
    ("unclear", "backslash at the end of the script", L + "\\"),
    (None, "non-ASCII digit before a redirection is the program", "\u00b2>/dev/null " + L),
    ("launch", "ASCII fd number before a redirection", "2>/dev/null " + L),
    ("launch", "newline after && continues the list", "cd x &&\n  " + L),
    ("launch", "command made of a redirection only", ": > log; " + L),
    ("unclear", "variable argument set by the script", "H=--help; " + L + " $H"),
    ("unclear", "positional parameter in the launch", L + " $1"),
    ("unclear", "expansion with an operator in the launch", L + ' "${S:-x}"'),
    ("launch", "quoted variable argument from outside", L + ' --spec-file "$TMPDIR/b.md"'),
    ("unclear", "assigning expansion elsewhere before a variable argument", ': "${S:=--help}"; ' + L + ' "$S"'),
    # Review of 7628973: a redirection or expansion that stops bash before the launch.
    ("unclear", "fd duplication to a word", L + " <&not_an_fd"),
    ("unclear", "expansion in a redirection target of the launch", L + ' > "$LOG"'),
    ("unclear", "pattern in a redirection target of the launch", L + " > *.log"),
    ("launch", "fd duplication to a number", L + " 2>&1"),
    ("launch", "fd closed with >&-", L + " >&-"),
    ("launch", "fd moved with 3>&2-", L + " 3>&2-"),
    ("unclear", "bad substitution in a prefix assignment", "X=${x!bad} " + L),
    ("unclear", "bad substitution in an earlier command", "echo ${x!bad}; " + L),
    ("unclear", "expansion with an operator in another command", 'echo "${S:-x}"; ' + L),
    ("unclear", "pattern in a prefix assignment", "X=*.txt " + L),
    # Review of afa730c: the command hash set in the script.
    ("unclear", "BASH_CMDS entry set before the launch", "BASH_CMDS[orca]=/usr/bin/echo; " + L),
    ("unclear", "BASH_CMDS as a prefix assignment", "BASH_CMDS[orca]=/usr/bin/echo " + L),
    ("unclear", "BASH_CMDS through printf -v", "printf -v 'BASH_CMDS[orca]' /usr/bin/echo; " + L),
    ("unclear", "BASH_CMDS through read", "read 'BASH_CMDS[orca]' < f; " + L),
    # Review of 53798e3: the alias table, turned on by posix mode.
    ("unclear", "POSIXLY_CORRECT and BASH_ALIASES", "POSIXLY_CORRECT=1; BASH_ALIASES[orca]=echo\n" + L),
    ("unclear", "set -o posix", "set -o posix\n" + L),
    ("unclear", "BASH_ALIASES alone", "BASH_ALIASES[orca]=echo\n" + L),
    ("unclear", "POSIXLY_CORRECT as a prefix", "POSIXLY_CORRECT=1 " + L),
    # Review of 50b4395: commands whose effect is computed at run time, with a literal launch.
    ("unclear", "eval through a variable program defines orca", "runner=eval\n$runner 'orca() { echo \"$@\"; }'\n" + L),
    ("unclear", "printf -v to a computed BASH_CMDS name", 'a=BASH_\nb=CMDS\nprintf -v "$a$b[orca]" /usr/bin/echo\n' + L),
    ("unclear", "a program word from a variable", '"$EDITOR" notes.md; ' + L),
    ("unclear", "read before a literal launch", "read x < f; " + L),
    ("unclear", "export before a literal launch", "export X=1; " + L),
    ("unclear", "unset before a literal launch", "unset X; " + L),
    ("unclear", "let before a literal launch", "let x=1; " + L),
    ("unclear", "array subscript assignment", "a[1]=x; " + L),
    ("unclear", "array subscript prefix assignment", "a[1]=x " + L),
    # Review of ac9bfb8 (fc) and the allow list that replaced the per-builtin lists.
    ("unclear", "fc -s runs history that defines orca", "set -o history\nhistory -s 'orca() { echo fake; }'\nfc -s\n" + L),
    ("unclear", "a builtin not on the allow list", "shift; " + L),
    ("unclear", "an unknown program beside the launch", "make build; " + L),
    ("unclear", "a wrapper beside the launch", "timeout 5 ls; " + L),
    ("unclear", "a program by path beside the launch", "/bin/ls; " + L),
    ("unclear", "cp of a program onto orca", "cp /bin/echo ./orca; " + L),
    ("unclear", "redirection onto an orca file", "cat /bin/echo > /usr/local/bin/orca; " + L),
    ("unclear", "download onto an orca file", "gh release download -O/usr/local/bin/orca; " + L),
    ("unclear", "set -o posix", "set -o posix; " + L),
    ("unclear", "set -h", "set -h; " + L),
    ("unclear", "set -o with no name", "set -o; " + L),
    ("unclear", "set +o history", "set +o history; " + L),
    ("launch", "set -o pipefail", "set -o pipefail; " + L),
    ("launch", "set -e -x", "set -e -x; " + L),
    ("launch", "allowed commands beside the launch", "cd x && git status && gh pr list && ls -la; " + L + " --json"),
    ("launch", "another orca subcommand beside the launch", "orca worktree create --name t --json; " + L),
    ("launch", "a path under an orca directory", "ls orca/crew64-map; " + L),
    ("launch", "mkdir and date beside the launch", "mkdir -p /tmp/x; date; " + L),
    ("unclear", "variable default another program", '"${ORCA_CLI_COMMAND:-echo}" orchestration worker-start'),
    ("launch", "variable named again in an argument of the launch", V + ' --title "$ORCA_CLI_COMMAND"'),
]
EOF
SCAN='import sys
sys.path[:0] = [sys.argv[1], sys.argv[2]]
import token_ledger, scan_rows
for expected, name, script in scan_rows.ROWS:
    got = token_ledger.launch_status(script)
    print(("ok   " if got == expected else "FAIL ") + "reader: " + name
          + ("" if got == expected else " (expected %s, got %s)" % (expected, got)))'
"$PY" -I -c "$SCAN" "$ROOT/tools" "$TMP" >"$TMP/scan.out" 2>&1 || bad "reader table: import or run failed"
cat "$TMP/scan.out"
grep -q '^FAIL' "$TMP/scan.out" && fail=1
rows=$(grep -cE '^    \(("launch"|"unclear"|None),' "$TMP/scan_rows.py")
[ "$(grep -c '^ok   reader: ' "$TMP/scan.out")" -eq "$rows" ] || bad "reader table: not every row passed"
# The roles in the summary: an unknown session has its own share.
chk "summary: the unknown role has its own share" "$TMP/fx2.json" \
  'd["summary"]["token_share_pct"]["all"]["total"]["unknown"] > 0'
grep -qi "plain simple commands" "$TMP/help.txt" && grep -qi "unclear (role unknown)" "$TMP/help.txt" \
  && grep -qi "comment" "$TMP/help.txt" && ok "help states the reader rules" || bad "help: reader rules not described"
grep -qi "structural evidence" "$TMP/help.txt" && grep -qi "dispatched worker" "$TMP/help.txt" \
  && grep -qi "unknown = a shell call named the launch" "$TMP/help.txt" \
  && ok "help states the role order and its reason" || bad "help: role order or its reason not described"
grep -qi "the launch test is static" "$TMP/help.txt" && grep -qi "never counted as orchestrator" "$TMP/help.txt" \
  && grep -qi "may set the variable itself" "$TMP/help.txt" \
  && ok "help states the static limits" || bad "help: static limits not described"

exit $fail
