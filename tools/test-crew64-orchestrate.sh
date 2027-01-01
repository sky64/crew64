#!/usr/bin/env bash
# Test for tools/crew64-orchestrate. Runs against a throwaway repository with
# Orca stubbed through ORCA_CLI_COMMAND; nothing is launched. Exit 0 = all pass.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
START="$ROOT/tools/crew64-orchestrate"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
TMP="$(cd "$TMP" && pwd -P)"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"; : > "$GIT_CONFIG_GLOBAL"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
git -C "$TMP" init -q main && git -C "$TMP/main" commit -q --allow-empty -m init
git -C "$TMP/main" worktree add -q "$TMP/wt" -b wt
mkdir -p "$TMP/main/sub" "$TMP/plain"
M="$TMP/main"

# The stub answers `repo show` with a fixed id and the path it was asked for
# (or $M for a name), and records the selector and every launch argument, one
# per line, so a test can compare them exactly.
SHOWN="$TMP/shown"; LAUNCH="$TMP/launch"
cat > "$TMP/orca-stub" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "repo show")
    printf '%s\n' "\$4" >> "$SHOWN"
    case "\$4" in
      name:unknown) exit 1 ;;
      name:broken) echo '{"ok":true,"result":{}}' ;;
      name:*) printf '{"ok":true,"result":{"repo":{"id":"repo-1","path":"%s"}}}\n' "$M" ;;
      path:*) printf '{"ok":true,"result":{"repo":{"id":"repo-1","path":"%s"}}}\n' "\${4#path:}" ;;
    esac ;;
  "agent launch") printf '%s\n' "\$@" > "$LAUNCH"; echo launched ;;
  *) exit 9 ;;
esac
STUB
chmod +x "$TMP/orca-stub"
export ORCA_CLI_COMMAND="$TMP/orca-stub"
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
reset() { rm -f "$SHOWN" "$LAUNCH"; }
expect_launch() { # <request as it should appear in the prompt>
  printf '%s\n' agent launch --agent claude --worktree "id:repo-1::$M" --prompt \
    "Use the crew64:orchestrator skill and run this job in this repository." "" "$1"
}

# 1. a main checkout given by path
reset; out="$(bash "$START" "$M" "fix the login bug" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$out" = launched ] && [ "$(cat "$SHOWN")" = "path:$M" ] && ok "path: the repository is looked up by its path" || bad "path lookup: rc=$rc out=$out shown=$(cat "$SHOWN" 2>/dev/null)"
[ "$(cat "$LAUNCH" 2>/dev/null)" = "$(expect_launch "fix the login bug")" ] && ok "path: Claude is launched in the main checkout with the skill and the request" || bad "launch arguments: $(cat "$LAUNCH" 2>/dev/null)"

# 2. a linked worktree and a subdirectory resolve to the main checkout
reset; bash "$START" "$TMP/wt" "a job" >/dev/null 2>&1
[ "$(cat "$SHOWN" 2>/dev/null)" = "path:$M" ] && ok "a linked worktree resolves to the main checkout" || bad "worktree: shown=$(cat "$SHOWN" 2>/dev/null)"
reset; (cd "$M/sub" && bash "$START" . "a job" >/dev/null 2>&1)
[ "$(cat "$SHOWN" 2>/dev/null)" = "path:$M" ] && ok "a subdirectory given as . resolves to the main checkout" || bad "subdirectory: shown=$(cat "$SHOWN" 2>/dev/null)"

# 3. a directory that is not a git repository is looked up as it is
reset; bash "$START" "$TMP/plain" "a job" >/dev/null 2>&1
[ "$(cat "$SHOWN" 2>/dev/null)" = "path:$TMP/plain" ] && ok "a plain directory is looked up by its own path" || bad "plain directory: shown=$(cat "$SHOWN" 2>/dev/null)"

# 4. anything that is not a directory is an Orca repository name
reset; out="$(cd "$TMP" && bash "$START" my-app "a job" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$SHOWN")" = "name:my-app" ] && [ "$(cat "$LAUNCH" 2>/dev/null)" = "$(expect_launch "a job")" ] && ok "name: looked up by name, launched at the path Orca gives" || bad "name: rc=$rc out=$out shown=$(cat "$SHOWN" 2>/dev/null)"

# 5. the request reaches the prompt unchanged: unquoted words are joined, and
# quotes, dollar signs and newlines survive
reset; bash "$START" my-app fix the login bug >/dev/null 2>&1
[ "$(cat "$LAUNCH" 2>/dev/null)" = "$(expect_launch "fix the login bug")" ] && ok "unquoted request words are joined with spaces" || bad "unquoted request: $(cat "$LAUNCH" 2>/dev/null)"
REQ='say "hi" to $USER; `date`'$'\n''second line'
reset; bash "$START" my-app "$REQ" >/dev/null 2>&1
[ "$(cat "$LAUNCH" 2>/dev/null)" = "$(expect_launch "$REQ")" ] && ok "quotes, dollar signs, backticks and newlines survive" || bad "special characters: $(cat "$LAUNCH" 2>/dev/null)"

# 6. failures stop before anything is launched
reset; out="$(bash "$START" unknown "a job" 2>&1)"; rc=$?
[ "$rc" = 1 ] && [ ! -e "$LAUNCH" ] && case "$out" in *"no repository for name:unknown"*) true;; *) false;; esac && ok "a repository Orca does not know: exit 1, nothing launched" || bad "unknown repository: rc=$rc out=$out"
reset; out="$(bash "$START" broken "a job" 2>&1)"; rc=$?
[ "$rc" = 1 ] && [ ! -e "$LAUNCH" ] && case "$out" in *"could not read the repo id"*) true;; *) false;; esac && ok "an answer without an id and path: exit 1, nothing launched" || bad "broken answer: rc=$rc out=$out"
reset; out="$(bash "$START" my-app 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ ! -e "$SHOWN" ] && case "$out" in *usage:*) true;; *) false;; esac && ok "no request: exit 2 with the usage line, Orca not reached" || bad "no request: rc=$rc out=$out"
reset; out="$(bash "$START" my-app "  " 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ ! -e "$SHOWN" ] && ok "a blank request: exit 2, Orca not reached" || bad "blank request: rc=$rc out=$out"
reset; out="$(bash "$START" 2>&1)"; rc=$?
[ "$rc" = 2 ] && [ ! -e "$SHOWN" ] && ok "no arguments: exit 2, Orca not reached" || bad "no arguments: rc=$rc out=$out"

# 7. it works through a symlink on PATH, the way it is installed
mkdir -p "$TMP/bin"; ln -s "$START" "$TMP/bin/crew64-orchestrate"
reset; out="$(PATH="$TMP/bin:$PATH" crew64-orchestrate --help 2>&1)"; rc=$?
[ "$rc" = 0 ] && case "$out" in *"usage: crew64-orchestrate"*) true;; *) false;; esac && ok "--help prints the usage through a symlink" || bad "--help: rc=$rc out=$out"
reset; PATH="$TMP/bin:$PATH" crew64-orchestrate my-app "a job" >/dev/null 2>&1
[ "$(cat "$LAUNCH" 2>/dev/null)" = "$(expect_launch "a job")" ] && ok "launches through a symlink" || bad "symlink launch: $(cat "$LAUNCH" 2>/dev/null)"

exit $fail
