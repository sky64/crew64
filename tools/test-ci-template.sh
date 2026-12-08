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

exit $fail
