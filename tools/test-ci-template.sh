#!/usr/bin/env bash
# Unit test for config/ci/ci.sh (the starter CI check script template).
# Runs against throwaway directories; package managers are stubbed on PATH.
# Exit 0 = all pass.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CI_SH="$ROOT/config/ci/ci.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# 1. no stack: the warning annotation, exit 0
R1="$TMP/empty"; mkdir -p "$R1"
out="$(cd "$R1" && bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && case "$out" in *"::warning::.github/ci.sh found no test suite; add this project's checks to it"*) true;; *) false;; esac && ok "no stack: exit 0 with the warning annotation" || bad "no stack: rc=$rc out=$out"

# 2. package.json whose test script is npm's placeholder counts as no stack
R2="$TMP/node"; mkdir -p "$R2"
printf '{"scripts": {"test": "echo \\"Error: no test specified\\" && exit 1"}}\n' > "$R2/package.json"
out="$(cd "$R2" && bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && case "$out" in *"found no test suite"*) true;; *) false;; esac && ok "npm placeholder test script: no stack runs, warning, exit 0" || bad "placeholder: rc=$rc out=$out"

# 3. go.mod with a failing `go` stub: runs `go test ./...` and exits non-zero
R3="$TMP/go"; mkdir -p "$R3" "$TMP/bin-fail"; : > "$R3/go.mod"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 1\n' "$TMP/go-calls" > "$TMP/bin-fail/go"; chmod +x "$TMP/bin-fail/go"
out="$(cd "$R3" && PATH="$TMP/bin-fail:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" != 0 ] && [ "$(cat "$TMP/go-calls")" = "test ./..." ] && ok "failing go stub: runs go test ./... and exits non-zero" || bad "go fail: rc=$rc calls=$(cat "$TMP/go-calls" 2>/dev/null) out=$out"

# 4. go.mod with a succeeding `go` stub: exit 0, no warning
mkdir -p "$TMP/bin-ok"; printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin-ok/go"; chmod +x "$TMP/bin-ok/go"
out="$(cd "$R3" && PATH="$TMP/bin-ok:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! printf '%s' "$out" | grep -q 'found no test suite' && ok "succeeding go stub: exit 0 with no warning" || bad "go ok: rc=$rc out=$out"

# 5. a real Node test script with a stubbed npm runs install then test
R5="$TMP/node-real"; mkdir -p "$R5" "$TMP/bin-npm"
printf '{"scripts": {"test": "jest"}}\n' > "$R5/package.json"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$TMP/npm-calls" > "$TMP/bin-npm/npm"; chmod +x "$TMP/bin-npm/npm"
out="$(cd "$R5" && PATH="$TMP/bin-npm:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(sort "$TMP/npm-calls" | tr '\n' ' ')" = "install test " ] && ! printf '%s' "$out" | grep -q 'found no test suite' && ok "Node with no lockfile: npm install then npm test, exit 0" || bad "node: rc=$rc calls=$(sort "$TMP/npm-calls" 2>/dev/null | tr '\n' ' ') out=$out"


# A python3 stub records every call; `python3 -c` (the package.json reader)
# runs on the real interpreter, every other call (pip, pytest) only records.
REAL_PY="$(command -v python3)"
mkpy() {  # mkpy <dir> <calls file> <exit code for -m pytest>
  mkdir -p "$1"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n[ "$1" != -c ] || exec "%s" "$@"\n[ "$*" != "-m pytest" ] || exit %s\nexit 0\n' "$2" "$REAL_PY" "$3" > "$1/python3"
  chmod +x "$1/python3"
}

# 6. regression: tests inside node_modules, .venv, venv, .git, .tox and
# __pycache__ are not project tests; with requirements.txt and a real Node test
# script, Node runs and python3 is never asked to run pip or pytest
R6="$TMP/node-deps"; mkdir -p "$R6"; mkpy "$TMP/bin-py6" "$TMP/py6-calls" 0
printf '{"scripts": {"test": "jest"}}\n' > "$R6/package.json"; : > "$R6/requirements.txt"
for d in node_modules/pkg/tests .venv/lib/tests venv/tests .git/tests .tox/py/tests __pycache__/tests; do mkdir -p "$R6/$d"; done
: > "$R6/node_modules/pkg/test_dep.py"; : > "$R6/.venv/lib/dep_test.py"
: > "$TMP/py6-calls"; : > "$TMP/npm-calls"
out="$(cd "$R6" && PATH="$TMP/bin-py6:$TMP/bin-npm:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q '^-m ' "$TMP/py6-calls" && [ "$(sort "$TMP/npm-calls" | tr '\n' ' ')" = "install test " ] && ! printf '%s' "$out" | grep -q 'Python:' && ok "dependency-dir tests only: Node runs, no pip or pytest call, exit 0" || bad "deps: rc=$rc py=$(tr '\n' ';' < "$TMP/py6-calls") npm=$(tr '\n' ';' < "$TMP/npm-calls") out=$out"
# the same tree with only requirements.txt (no Node): no stack, the warning
rm "$R6/package.json"; : > "$TMP/py6-calls"
out="$(cd "$R6" && PATH="$TMP/bin-py6:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$TMP/py6-calls" ] && case "$out" in *"found no test suite"*) true;; *) false;; esac && ok "dependency-dir tests only, no Node: no python3 call at all, warning, exit 0" || bad "deps no node: rc=$rc py=$(tr '\n' ';' < "$TMP/py6-calls") out=$out"

# 7. Python project: requirements.txt, pyproject.toml and tests/ run the
# installs and pytest in order
R7="$TMP/py"; mkdir -p "$R7/tests"; : > "$R7/requirements.txt"; : > "$R7/pyproject.toml"; : > "$R7/tests/test_a.py"
mkpy "$TMP/bin-py7" "$TMP/py7-calls" 0
out="$(cd "$R7" && PATH="$TMP/bin-py7:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
want7='-m pip install -r requirements.txt;-m pip install -e .;-m pip install pytest;-m pytest;'
[ "$rc" = 0 ] && [ "$(tr '\n' ';' < "$TMP/py7-calls")" = "$want7" ] && ! printf '%s' "$out" | grep -q 'found no test suite' && ok "Python project: pip install -r, pip install -e ., pip install pytest, then pytest; exit 0" || bad "python: rc=$rc calls=$(tr '\n' ';' < "$TMP/py7-calls" 2>/dev/null) out=$out"
# a failing pytest fails the script
mkpy "$TMP/bin-py7f" "$TMP/py7f-calls" 1
out="$(cd "$R7" && PATH="$TMP/bin-py7f:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" != 0 ] && [ "$(tail -1 "$TMP/py7f-calls")" = "-m pytest" ] && ok "Python project with failing pytest: exits non-zero" || bad "python fail: rc=$rc calls=$(tr '\n' ';' < "$TMP/py7f-calls" 2>/dev/null)"

# 8. pnpm: pnpm-lock.yaml selects corepack enable, a frozen install and pnpm test
R8="$TMP/pnpm"; mkdir -p "$R8" "$TMP/bin-pnpm"
printf '{"scripts": {"test": "vitest"}}\n' > "$R8/package.json"; : > "$R8/pnpm-lock.yaml"
for t in corepack pnpm npm; do
  printf '#!/usr/bin/env bash\nprintf "%s %%s\\n" "$*" >> "%s"\nexit 0\n' "$t" "$TMP/pnpm-calls" > "$TMP/bin-pnpm/$t"; chmod +x "$TMP/bin-pnpm/$t"
done
out="$(cd "$R8" && PATH="$TMP/bin-pnpm:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(tr '\n' ';' < "$TMP/pnpm-calls")" = "corepack enable;pnpm install --frozen-lockfile;pnpm test;" ] && ok "pnpm lockfile: corepack enable, pnpm install --frozen-lockfile, pnpm test; no npm" || bad "pnpm: rc=$rc calls=$(tr '\n' ';' < "$TMP/pnpm-calls" 2>/dev/null) out=$out"

# 9. package.json without scripts counts as no stack
R9="$TMP/node-noscripts"; mkdir -p "$R9"; printf '{"name": "x"}\n' > "$R9/package.json"
: > "$TMP/npm-calls"
out="$(cd "$R9" && PATH="$TMP/bin-npm:$PATH" bash "$CI_SH" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$TMP/npm-calls" ] && case "$out" in *"found no test suite"*) true;; *) false;; esac && ok "package.json without scripts: no npm call, warning, exit 0" || bad "no scripts: rc=$rc npm=$(cat "$TMP/npm-calls") out=$out"

exit $fail
