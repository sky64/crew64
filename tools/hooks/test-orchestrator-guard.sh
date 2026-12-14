#!/usr/bin/env bash
# Unit test for tools/hooks/orchestrator-guard.py. Runs the hook against a
# throwaway repo (main checkout) and two worktrees of it, one with a space in
# its path. Exit 0 = all pass.
set -u
HOOK="$(cd "$(dirname "$0")" && pwd)/orchestrator-guard.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"; : > "$GIT_CONFIG_GLOBAL"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
git -C "$TMP" init -q main && git -C "$TMP/main" commit -q --allow-empty -m init
git -C "$TMP/main" worktree add -q "$TMP/wt" -b wt
git -C "$TMP/main" worktree add -q "$TMP/wt with space" -b wt-space
fail=0
run() { # expected_exit cwd tool json_input
  local exp="$1" cwd="$2" tool="$3" input="$4"
  printf '{"tool_name":"%s","cwd":"%s","tool_input":%s}' "$tool" "$cwd" "$input" \
    | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>/dev/null; local got=$?
  if [ "$got" = "$exp" ]; then echo "ok   exit $got  $tool $(echo "$input" | cut -c1-60)"
  else echo "FAIL exit $got (want $exp)  cwd=$cwd $tool $input"; fail=1; fi
}
raw() { # expected_exit label raw_stdin ; stderr must be non-empty
  local exp="$1" label="$2" input="$3" err
  err="$(printf '%s' "$input" | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>&1 >/dev/null)"; local got=$?
  if [ "$got" = "$exp" ] && [ -n "$err" ]; then echo "ok   exit $got  $label"
  else echo "FAIL exit $got (want $exp, stderr '$err')  $label"; fail=1; fi
}
runenv() { # VAR=value expected_exit cwd tool json_input
  local envpair="$1" exp="$2" cwd="$3" tool="$4" input="$5"
  printf '{"tool_name":"%s","cwd":"%s","tool_input":%s}' "$tool" "$cwd" "$input" \
    | env ORCHESTRATOR_GUARD= "$envpair" python3 -I "$HOOK" 2>/dev/null; local got=$?
  if [ "$got" = "$exp" ]; then echo "ok   exit $got  [$envpair] $tool $(echo "$input" | cut -c1-50)"
  else echo "FAIL exit $got (want $exp)  [$envpair] cwd=$cwd $tool $input"; fail=1; fi
}
M="$TMP/main"; W="$TMP/wt"; WS="$TMP/wt with space"

# Original cases: main checkout denies writes, allows reads.
run 2 "$M" Write  '{"file_path":"x.md","content":"hi"}'
run 2 "$M" Edit   '{"file_path":"x.md","old_string":"a","new_string":"b"}'
run 2 "$M" Bash   '{"command":"cat > docs/x.md <<EOF\nhi\nEOF"}'
run 2 "$M" Bash   '{"command":"sed -i s/a/b/ README.md"}'
run 2 "$M" Bash   '{"command":"git commit -m x"}'
run 2 "$M" Bash   '{"command":"echo hi | tee out.txt"}'
run 2 "$M" Bash   '{"command":"python3 -c \"open(\\\"f\\\",\\\"w\\\")\""}'
run 0 "$M" Bash   '{"command":"git diff --check"}'
run 0 "$M" Bash   '{"command":"cat README.md | head"}'
run 0 "$M" Bash   '{"command":"cargo test 2>&1 | tail"}'
run 0 "$M" Bash   '{"command":"orca worktree create --name t --agent claude --prompt x"}'
run 0 "$M" Bash   '{"command":"orca-ide worktree create --name t --agent claude --prompt x"}'
run 2 "$M" Bash   '{"command":"orca worktree create --prompt x > out.txt"}'
run 0 "$M" Bash   '{"command":"ls > /dev/null; grep -r x . 2>/dev/null"}'
run 0 "$M" Read   '{"file_path":"x.md"}'
run 0 "$W" Write  '{"file_path":"x.md","content":"hi"}'
run 0 "$W" Bash   '{"command":"git commit -m x"}'
run 0 "$W" Bash   '{"command":"cat > docs/x.md <<EOF\nhi\nEOF"}'

# P1: worktree writes must stay inside the worktree.
run 0 "$W" Write  "{\"file_path\":\"$W/docs/new.md\",\"content\":\"hi\"}"
run 2 "$W" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"
run 2 "$W" Edit   '{"file_path":"../main/AGENTS.md","old_string":"a","new_string":"b"}'
run 0 "$W" MultiEdit '{"file_path":"/tmp/outside.md","edits":[]}'   # scratch: allowed since the field fixes
run 2 "$W" NotebookEdit '{"notebook_path":"../main/n.ipynb","new_source":"x"}'
run 2 "$W" Write  '{"content":"no path"}'

# Field fixes 2026-11-18: the session scratchpad under /tmp or $TMPDIR is writable from any checkout.
run 0 "$M" Write  '{"file_path":"/tmp/brief.md","content":"hi"}'
run 0 "$W" Edit   '{"file_path":"/tmp/brief.md","old_string":"a","new_string":"b"}'
run 2 "$M" Write  '{"file_path":"/tmp/../etc/passwd","content":"hi"}'
mkdir -p "$TMP/scratch"; ln -s "$M" "$TMP/scratch/repo"; ln -s "$TMP/scratch" "/tmp/guardtest-$$"
run 2 "$M" Write  "{\"file_path\":\"/tmp/guardtest-$$/repo/x.md\",\"content\":\"hi\"}"   # symlink out of /tmp into the repo
rm -f "/tmp/guardtest-$$"
# A tmpfs directory outside /tmp for the positive TMPDIR cases (a custom scratch root must
# be tmpfs or ramfs). XDG_RUNTIME_DIR, then /dev/shm; otherwise the positive cases are skipped.
tmpfs_base=""
for cand in "${XDG_RUNTIME_DIR:-}" /dev/shm; do
  [ -n "$cand" ] && [ -d "$cand" ] && [ -w "$cand" ] && case "$(stat -f -c %T "$cand" 2>/dev/null)" in tmpfs|ramfs) tmpfs_base="$cand"; break;; esac
done
if [ -n "$tmpfs_base" ]; then
  SCR="$(mktemp -d -p "$tmpfs_base" guardtest.XXXXXX)"   # outside /tmp, so only the TMPDIR rule can allow it
  runenv TMPDIR="$SCR" 0 "$M" Write "{\"file_path\":\"$SCR/b.md\",\"content\":\"hi\"}"                  # TMPDIR allowance
  runenv TMPDIR="$SCR" 0 "$M" Write "{\"file_path\":\"$SCR/new/dir/b.md\",\"content\":\"hi\"}"          # nonexistent parents
  run 2 "$M" Write  "{\"file_path\":\"$SCR/b.md\",\"content\":\"hi\"}"                                   # same path without TMPDIR: denied
  rmdir "$SCR"
else
  echo "skip TMPDIR positive cases: no writable tmpfs outside /tmp (XDG_RUNTIME_DIR, /dev/shm)"
fi
# A non-tmpfs directory outside any repository for the negative TMPDIR case: $HOME, then
# /var/tmp (CI runners and test sandboxes may put HOME on a tmpfs); otherwise skipped.
disk_base=""
for cand in "$HOME" /var/tmp; do
  [ -d "$cand" ] && [ -w "$cand" ] && case "$(stat -f -c %T "$cand" 2>/dev/null)" in tmpfs|ramfs|"") ;; *) disk_base="$cand"; break;; esac
done
if [ -n "$disk_base" ]; then
  SCRH="$(mktemp -d -p "$disk_base" guardtest.XXXXXX)"
  runenv TMPDIR="$SCRH" 2 "$M" Write "{\"file_path\":\"$SCRH/b.md\",\"content\":\"hi\"}"                 # TMPDIR on a non-tmpfs filesystem: not scratch
  rmdir "$SCRH"
else
  echo "skip TMPDIR non-tmpfs case: neither \$HOME nor /var/tmp is a writable non-tmpfs directory"
fi
runenv TMPDIR="$M/tmp" 2 "$M" Write "{\"file_path\":\"$M/tmp/b.md\",\"content\":\"hi\"}"              # TMPDIR inside the repo: ignored
run 2 "$M" Write  '{"file_path":"tmp/b.md","content":"hi"}'                                             # relative: not scratch
# Codex review of PR 20, cycle 1: git metadata, skewed git discovery and bind mounts are never scratch.
run 2 "$M" Write  "{\"file_path\":\"$M/.git/config\",\"content\":\"hi\"}"                      # (1) own .git from main
run 2 "$W" Write  "{\"file_path\":\"$M/.git/hooks/new\",\"content\":\"hi\"}"                   # (1) main's .git from a worktree
git -C "$TMP" init -q other && git -C "$TMP/other" commit -q --allow-empty -m o; mkdir -p "$TMP/other/sub"
run 2 "$W" Write  "{\"file_path\":\"$TMP/other/.git/hooks/new\",\"content\":\"hi\"}"           # (1) another repo's .git
run 2 "$W" Write  "{\"file_path\":\"$TMP/other/sub/file\",\"content\":\"hi\"}"                 # another repo under /tmp
runenv GIT_DIR="$TMP/nonexistent" 2 "$W" Write "{\"file_path\":\"$TMP/other/sub/file\",\"content\":\"hi\"}"   # (2) invalid GIT_DIR
runenv GIT_CEILING_DIRECTORIES="$TMP/other" 2 "$W" Write "{\"file_path\":\"$TMP/other/sub/deeper/file\",\"content\":\"hi\"}"  # (2) ceiling hides the repo
if unshare -Urm true 2>/dev/null; then
  # (3) a bind mount of the main checkout's docs/ onto a scratch dir aliases the repo; realpath cannot see it.
  mkdir -p "$M/docs" "$TMP/bindscratch"
  got="$(unshare -Urm bash -c "mount --bind '$M/docs' '$TMP/bindscratch' && printf '{\"tool_name\":\"Write\",\"cwd\":\"%s\",\"tool_input\":{\"file_path\":\"%s\",\"content\":\"hi\"}}' '$M' '$TMP/bindscratch/new.md' | ORCHESTRATOR_GUARD= python3 -I '$HOOK' >/dev/null 2>&1; echo \$?")"
  [ "$got" = 2 ] && echo "ok   exit 2  Write via bind mount of the repo onto /tmp (namespace)" || { echo "FAIL exit $got (want 2)  bind-mounted repo dir under /tmp"; fail=1; }
else
  echo "skip bind-mount case: unshare -Urm unavailable"
fi
# Codex cycle 2: git metadata behind a symlinked .git or a separate git dir; TMPDIR aliasing a repo via bind mount.
git -C "$TMP" init -q symrepo && git -C "$TMP/symrepo" commit -q --allow-empty -m s
mv "$TMP/symrepo/.git" "$TMP/detached-meta" && ln -s "$TMP/detached-meta" "$TMP/symrepo/.git"
run 2 "$M" Write  "{\"file_path\":\"$TMP/symrepo/.git/config\",\"content\":\"hi\"}"             # F1: .git is a symlink; resolved path has no .git segment
run 2 "$M" Write  "{\"file_path\":\"$TMP/detached-meta/config\",\"content\":\"hi\"}"             # F1: the git admin dir reached directly
run 2 "$M" Write  "{\"file_path\":\"$TMP/detached-meta/hooks/new/deep\",\"content\":\"hi\"}"     # F1: nonexistent descendant of an admin dir
git init -q --separate-git-dir "$TMP/separate-meta" "$TMP/seprepo" && git -C "$TMP/seprepo" commit -q --allow-empty -m s
run 2 "$M" Write  "{\"file_path\":\"$TMP/separate-meta/config\",\"content\":\"hi\"}"             # F1: separate git dir
run 2 "$M" Write  "{\"file_path\":\"$TMP/seprepo/.git\",\"content\":\"hi\"}"                      # F1: the .git file itself
if unshare -Urm true 2>/dev/null; then
  SCR2="$(mktemp -d -p "${tmpfs_base:-$HOME}" guardtest.XXXXXX)"
  got="$(unshare -Urm bash -c "mount --bind '$M/docs' '$SCR2' && printf '{\"tool_name\":\"Write\",\"cwd\":\"%s\",\"tool_input\":{\"file_path\":\"%s\",\"content\":\"hi\"}}' '$M' '$SCR2/new/file' | TMPDIR='$SCR2' ORCHESTRATOR_GUARD= python3 -I '$HOOK' >/dev/null 2>&1; echo \$?")"
  [ "$got" = 2 ] && echo "ok   exit 2  Write under TMPDIR that is a bind mount of the repo (namespace)" || { echo "FAIL exit $got (want 2)  TMPDIR is a bind mount of a repo dir"; fail=1; }
  rmdir "$SCR2" 2>/dev/null
else
  echo "skip TMPDIR bind-mount case: unshare -Urm unavailable"
fi
# Codex cycle 3: a linked worktree's admin dir (HEAD + commondir, no objects/) moved outside any .git ancestor.
git -C "$M" worktree add -q "$TMP/wt5" -b wt5
mv "$M/.git/worktrees/wt5" "$TMP/wt5-admin" && printf '%s\n' "$M/.git" > "$TMP/wt5-admin/commondir" && printf 'gitdir: %s\n' "$TMP/wt5-admin" > "$TMP/wt5/.git"
git -C "$TMP/wt5" status --porcelain >/dev/null 2>&1 && echo "ok   fixture: relocated worktree admin dir is git-valid" || { echo "FAIL fixture: relocated admin dir not git-valid"; fail=1; }
run 2 "$M" Write  "{\"file_path\":\"$TMP/wt5-admin/HEAD\",\"content\":\"hi\"}"                   # relocated admin dir, from main
run 2 "$M" Write  "{\"file_path\":\"$TMP/wt5-admin/config-new\",\"content\":\"hi\"}"             # nonexistent descendant
run 2 "$W" Write  "{\"file_path\":\"$TMP/wt5-admin/commondir\",\"content\":\"hi\"}"              # from a worktree

# P1: orca exemption only for a single plain invocation.
run 2 "$M" Bash   '{"command":"orca status; git add README.md"}'
run 2 "$M" Bash   '{"command":"orca status && git commit -m x"}'
run 2 "$M" Bash   '{"command":"orca status | tee out.txt"}'
run 2 "$M" Bash   '{"command":"orca status $(git add README.md)"}'
run 0 "$M" Bash   '{"command":"orca status --json"}'

# P2: git with leading global options, config writes, read-only forms.
run 2 "$M" Bash   '{"command":"git -c user.name=x commit -m y"}'
run 2 "$M" Bash   '{"command":"git --git-dir=.git commit -m y"}'
run 2 "$M" Bash   '{"command":"git --no-pager -C . add README.md"}'
run 2 "$M" Bash   '{"command":"git config set user.name x"}'
run 2 "$M" Bash   '{"command":"git config user.name x"}'
run 2 "$M" Bash   '{"command":"git config --global --unset user.name"}'
run 0 "$M" Bash   '{"command":"git config --get user.name"}'
run 0 "$M" Bash   '{"command":"git config --list"}'
run 0 "$M" Bash   '{"command":"git -c core.pager=cat log --oneline -3"}'
run 2 "$M" Bash   '{"command":"ls && git push origin main"}'
run 2 "$M" Bash   '{"command":"true || git fetch origin"}'
run 2 "$M" Bash   '{"command":"echo a\ngit stash push -m x"}'
run 2 "$M" Bash   '{"command":"git tag v1"}'
run 0 "$M" Bash   '{"command":"git branch -d wt"}'                       # decision 0014: merged-only delete allowed
run 2 "$M" Bash   '{"command":"git branch newbranch"}'
run 2 "$M" Bash   '{"command":"git worktree add ../x"}'
run 2 "$M" Bash   '{"command":"git remote add up https://example.invalid/r.git"}'
run 2 "$M" Bash   '{"command":"git submodule update --init"}'
run 2 "$M" Bash   '{"command":"git update-ref refs/heads/main HEAD~1"}'
run 0 "$M" Bash   '{"command":"git worktree list --porcelain"}'
run 0 "$M" Bash   '{"command":"git tag --list"}'
run 0 "$M" Bash   '{"command":"git tag -l v*"}'
run 0 "$M" Bash   '{"command":"git stash list"}'
run 0 "$M" Bash   '{"command":"git branch --show-current"}'
run 0 "$M" Bash   '{"command":"git branch -a"}'
run 0 "$M" Bash   '{"command":"git branch"}'
run 0 "$M" Bash   '{"command":"git remote -v"}'
run 0 "$M" Bash   '{"command":"git submodule status"}'

# P2: sed -i anywhere, Python write variants, /tmp redirect with "..".
run 2 "$M" Bash   '{"command":"sed -e s/a/b/ -i README.md"}'
run 2 "$M" Bash   '{"command":"sed -n -e p --in-place=.bak README.md"}'
run 0 "$M" Bash   '{"command":"sed -n 1,5p README.md"}'
run 2 "$M" Bash   '{"command":"python3 -c \"from pathlib import Path; Path(\\\"f\\\").write_text(\\\"x\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import pathlib; pathlib.Path(\\\"f\\\").write_bytes(b\\\"x\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import shutil; shutil.copy(\\\"a\\\",\\\"b\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import shutil; shutil.move(\\\"a\\\",\\\"b\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import os; os.remove(\\\"a\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import os; os.rename(\\\"a\\\",\\\"b\\\")\""}'
run 2 "$M" Bash   '{"command":"python3 -c \"import os; os.unlink(\\\"a\\\")\""}'
run 2 "$M" Bash   '{"command":"echo x > /tmp/../etc/hosts"}'
run 0 "$M" Bash   '{"command":"echo x > /tmp/scratch.txt"}'

# P2: worktree path with a space is still detected as a worktree.
run 0 "$WS" Write '{"file_path":"x.md","content":"hi"}'
run 0 "$WS" Bash  '{"command":"git commit -m x"}'

# P2: invalid hook input denies with a diagnostic instead of failing open.
raw 2 "malformed JSON"        '{"tool_name": "Write", '
raw 2 "non-object payload"    '["Write"]'
raw 2 "missing tool_name"     "{\"cwd\":\"$M\",\"tool_input\":{\"file_path\":\"x.md\"}}"
raw 2 "tool_input not object" "{\"tool_name\":\"Write\",\"cwd\":\"$M\",\"tool_input\":\"x\"}"

# Cycle 2, P2: quote-aware and operator-aware parsing.
run 2 "$M" Bash   '{"command":"orca status&git add README.md"}'
run 2 "$M" Bash   '{"command":"git -c \"user.name=A;B\" commit -m x"}'
run 2 "$M" Bash   '{"command":"\"git\" commit -m x"}'
run 2 "$M" Bash   '{"command":"'"'"'git'"'"' add README.md"}'
run 2 "$M" Bash   '{"command":"git -c '"'"'core.pager=cat'"'"' add README.md"}'
run 2 "$M" Bash   '{"command":"(git add README.md)"}'
run 2 "$M" Bash   '{"command":"echo `git add README.md`"}'
run 2 "$M" Bash   '{"command":"echo \"$(git add README.md)\""}'
run 2 "$M" Bash   '{"command":"echo x`git add README.md`"}'
run 2 "$M" Bash   '{"command":"echo x$(git add README.md)"}'
run 2 "$M" Bash   '{"command":"echo \"unterminated"}'
run 2 "$M" Bash   '{"command":"echo hi >"}'
run 2 "$M" Bash   '{"command":"echo hi > README.md"}'
run 2 "$M" Bash   '{"command":"echo hi >> README.md"}'
run 2 "$M" Bash   '{"command":"echo hi &> README.md"}'
run 2 "$M" Bash   '{"command":"echo hi 2> README.md"}'
run 2 "$M" Bash   '{"command":"cat <<EOF > README.md\nhi\nEOF"}'
run 0 "$M" Bash   '{"command":"grep -n \"x>y\" README.md"}'
run 0 "$M" Bash   '{"command":"grep -n '"'"'a;b|c&&d'"'"' README.md"}'
run 0 "$M" Bash   '{"command":"echo \"a > b\" | cat"}'
run 0 "$M" Bash   '{"command":"ls 2>&1 >/dev/null"}'
run 0 "$M" Bash   '{"command":"ls >/tmp/out.txt 2>&1"}'
run 0 "$M" Bash   '{"command":"ls > $TMPDIR/out.txt; cat ${TMPDIR}/out.txt"}'
run 2 "$M" Bash   '{"command":"echo \"$(git rev-parse HEAD)\" | cat"}'
run 0 "$M" Bash   '{"command":"orca worktree create --prompt '"'"'run tests; then git add x'"'"'"}'

# Cycle 2, P2: git remote/tag/branch/stash/worktree/config/submodule check every argument.
run 2 "$M" Bash   '{"command":"git remote -v add up https://example.invalid/r.git"}'
run 2 "$M" Bash   '{"command":"git remote set-url origin x"}'
run 2 "$M" Bash   '{"command":"git remote show --delete origin"}'
run 2 "$M" Bash   '{"command":"git tag --list -a v2 -m x"}'
run 2 "$M" Bash   '{"command":"git branch -a -D wt"}'
run 2 "$M" Bash   '{"command":"git branch --show-current -m renamed"}'
run 2 "$M" Bash   '{"command":"git stash"}'
run 2 "$M" Bash   '{"command":"git stash show --include-untracked"}'
run 2 "$M" Bash   '{"command":"git worktree --porcelain add ../x"}'
run 2 "$M" Bash   '{"command":"git submodule status --init"}'
run 2 "$M" Bash   '{"command":"git config --get --unset user.name"}'
run 2 "$M" Bash   '{"command":"git config --file .gitconfig user.name x"}'
run 0 "$M" Bash   '{"command":"git remote --verbose"}'
run 0 "$M" Bash   '{"command":"git remote show origin"}'
run 0 "$M" Bash   '{"command":"git remote get-url --push origin"}'
run 0 "$M" Bash   '{"command":"git stash show -p stash@{0}"}'
run 0 "$M" Bash   '{"command":"git branch -vv"}'

# Cycle 2, P2: read-only false positives.
run 0 "$M" Bash   '{"command":"git config get user.name"}'
run 0 "$M" Bash   '{"command":"git config --file .gitconfig --get user.name"}'
run 0 "$M" Bash   '{"command":"git config --global --get user.name"}'
run 0 "$M" Bash   '{"command":"git config --system --get core.pager"}'
run 0 "$M" Bash   '{"command":"git config --show-origin --get user.name"}'
run 0 "$M" Bash   '{"command":"git config --show-origin"}'
run 0 "$M" Bash   '{"command":"git config --get-regexp ^user"}'
for sub in "merge-base HEAD main" "rev-list --count HEAD" "rev-parse HEAD" "ls-files" "ls-tree HEAD" \
           "ls-remote origin" "blame README.md" "describe --tags" "name-rev HEAD" "cat-file -p HEAD" \
           "for-each-ref refs/heads" "shortlog -sn" "reflog" "check-ignore x" "status --short" \
           "log --oneline -3" "show HEAD" "diff --stat" "grep -n x" "count-objects -v" \
           "var GIT_EDITOR" "help log" "version"; do
  run 0 "$M" Bash "{\"command\":\"git $sub\"}"
done
run 2 "$M" Bash   '{"command":"git gc"}'
run 2 "$M" Bash   '{"command":"git format-patch -1"}'

# Cycle 2, P3: Bash call with a missing or null command denies with a diagnostic.
raw 2 "Bash without command"  "{\"tool_name\":\"Bash\",\"cwd\":\"$M\",\"tool_input\":{}}"
raw 2 "Bash with null command" "{\"tool_name\":\"Bash\",\"cwd\":\"$M\",\"tool_input\":{\"command\":null}}"
raw 2 "Bash with list command" "{\"tool_name\":\"Bash\",\"cwd\":\"$M\",\"tool_input\":{\"command\":[\"ls\"]}}"

# Plugin wiring: run the exact command from hooks/hooks.json, with the plugin
# Decision 0005: features.orchestrator_guard in .claude/crew64.json,
# read from the MAIN checkout, with env overrides. cfg <dir> <true|false>
# writes the shipped defaults with the guard switch set.
DEFAULTS="$(cd "$(dirname "$0")/../.." && pwd)/config/crew64.defaults.json"
git config --global --add crew64.trustedRoot "$TMP/main"   # decision 0005: only a registered main checkout may govern
cfg() { mkdir -p "$1/.claude"; python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1])); d["features"]["orchestrator_guard"]=(sys.argv[3]=="true")
json.dump(d,open(sys.argv[2],"w"))' "$DEFAULTS" "$1/.claude/crew64.json" "$2"; }
cfg "$M" false
run 0 "$M" Write  '{"file_path":"x.md","content":"hi"}'                      # off by config allows
err="$(printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$M" | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>&1 >/dev/null)"
case "$err" in "orchestrator-guard: off by config"*) echo "ok   off-by-config prints its stderr line";; *) echo "FAIL off-by-config stderr: '$err'"; fail=1;; esac
cfg "$M" true; cfg "$W" false
run 2 "$W" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"             # worktree copy ignored, main copy on
rm -rf "$W/.claude"
printf 'not json' > "$M/.claude/crew64.json"
run 2 "$M" Write  '{"file_path":"x.md","content":"hi"}'                      # malformed → guard on
cfg "$M" false; sed -i 's/"version": 1/"version": 2/' "$M/.claude/crew64.json"
run 2 "$M" Write  '{"file_path":"x.md","content":"hi"}'                      # wrong version → guard on
cfg "$M" false
runenv CREW64_FEATURE_ORCHESTRATOR_GUARD=on  2 "$M" Write '{"file_path":"x.md","content":"hi"}'  # env beats file
rm -f "$M/.claude/crew64.json"
runenv CREW64_FEATURE_ORCHESTRATOR_GUARD=off 0 "$M" Write '{"file_path":"x.md","content":"hi"}'  # env alone turns off
# The new variable beats the legacy alias, in the hook as in crew64_config.
printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$M" \
  | env ORCHESTRATOR_GUARD=off CREW64_FEATURE_ORCHESTRATOR_GUARD=on python3 -I "$HOOK" 2>/dev/null; got=$?
[ "$got" = 2 ] && echo "ok   exit 2  [legacy off + new on] new variable wins" || { echo "FAIL exit $got (want 2) legacy off + new on"; fail=1; }
# A worktree whose commondir has been repointed at a repo INSIDE the worktree
# (planted by a worker) must not be able to switch the guard off: a config root
# that sits strictly inside the hook's cwd is ignored.
cfg "$M" true
git -C "$W" -c user.name=t -c user.email=t@x init -q planted 2>/dev/null; git -C "$W/planted" -c user.name=t -c user.email=t@x commit -q --allow-empty -m p
cfg "$W/planted" false
cp "$M/.git/worktrees/wt/commondir" "$TMP/commondir.bak"; printf '%s\n' "$W/planted/.git" > "$M/.git/worktrees/wt/commondir"
run 2 "$W" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"             # planted config inside cwd ignored
# Codex review of PR 14: the same attack with the root EQUAL to the worktree
# (a bare repo inside the worktree as commondir, config in the worktree root)...
git init -q --bare "$W/fake-common" 2>/dev/null; printf '%s\n' "$W/fake-common" > "$M/.git/worktrees/wt/commondir"
cfg "$W" false
run 2 "$W" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"             # root == worktree: ignored
rm -rf "$W/fake-common" "$W/.claude"
# ...and from a cwd NESTED inside the worktree, with the planted repo beside it.
printf '%s\n' "$W/planted/.git" > "$M/.git/worktrees/wt/commondir"; mkdir -p "$W/nested"
run 2 "$W/nested" Write "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"      # planted root inside the worktree: ignored
cp "$TMP/commondir.bak" "$M/.git/worktrees/wt/commondir"; rm -rf "$W/planted" "$W/nested"
# Security review: a worker converts its worktree into a standalone repo (rm the
# .git file, git init in place) so git_dir == common_dir there. Its config must
# not govern, because that root is not registered in the global git config.
W3="$TMP/wt3"; git -C "$M" worktree add -q "$W3" -b wt3; rm -f "$W3/.git"; git -C "$W3" -c user.name=t -c user.email=t@x init -q; git -C "$W3" -c user.name=t -c user.email=t@x commit -q --allow-empty -m c
cfg "$W3" false
run 2 "$W3" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"           # converted worktree: not a trusted root
# Codex cycle 2: the worker writes "." into its own admin commondir (plus
# objects/ and refs/) so git reports git_dir == common_dir for the worktree.
# The worktree toplevel is not a registered root, so its config is ignored.
W4="$TMP/wt4"; git -C "$M" worktree add -q "$W4" -b wt4
ADMIN="$(git -C "$W4" rev-parse --absolute-git-dir)"; mkdir -p "$ADMIN/objects" "$ADMIN/refs"
cp "$ADMIN/commondir" "$TMP/commondir4.bak"; printf '.\n' > "$ADMIN/commondir"
cfg "$W4" false
run 2 "$W4" Write  "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"           # commondir=. masquerade: ignored
cp "$TMP/commondir4.bak" "$ADMIN/commondir"
# An unregistered real main checkout is not trusted either: guard stays on.
M2="$TMP/main2"; git init -q "$M2" && git -C "$M2" -c user.name=t -c user.email=t@x commit -q --allow-empty -m init
cfg "$M2" false
run 2 "$M2" Write  '{"file_path":"x.md","content":"hi"}'                      # unregistered main: guard on
git config --global --add crew64.trustedRoot "$M2"
run 0 "$M2" Write  '{"file_path":"x.md","content":"hi"}'                      # registered: switch honoured
# A hook that cannot import crew64_config must still deny (never crash open).
mkdir -p "$TMP/alone/hooks" && cp "$HOOK" "$TMP/alone/hooks/orchestrator-guard.py"
printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$M" \
  | ORCHESTRATOR_GUARD= python3 -I "$TMP/alone/hooks/orchestrator-guard.py" 2>/dev/null; got=$?
[ "$got" = 2 ] && echo "ok   exit 2  hook without crew64_config denies" || { echo "FAIL exit $got (want 2) hook without crew64_config"; fail=1; }

# root variable set the way Claude Code sets it, in the main checkout.
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PLUGIN_CMD="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$ROOT/hooks/hooks.json")"
err="$(printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$M" \
  | CLAUDE_PLUGIN_ROOT="$ROOT" ORCHESTRATOR_GUARD= bash -c "$PLUGIN_CMD" 2>&1 >/dev/null)"; got=$?
# A missing script also exits 2 with stderr, so require the guard's own message.
if [ "$got" = 2 ] && [ -n "$err" ] && case "$err" in "orchestrator-guard: denied"*) true;; *) false;; esac; then echo "ok   exit $got  plugin hooks.json command denies Write in main checkout"
else echo "FAIL exit $got (want 2, stderr '$err')  plugin hooks.json command"; fail=1; fi

# Decision 0009, native mode: a session that moved into its task worktree (the
# hook payload carries that directory) may write there, and is still denied
# the main checkout by absolute path. The pair is the whole mechanism. It
# covers the file write tools; Bash is not checked in a worktree (the
# documented tripwire limit, docs/05 Enforcement).
native_pair() { # label
  local inside outside
  printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$W" \
    | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>/dev/null; inside=$?
  printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"%s/x.md","content":"hi"}}' "$W" "$M" \
    | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>/dev/null; outside=$?
  if [ "$inside" = 0 ] && [ "$outside" = 2 ]; then echo "ok   $1"
  else echo "FAIL $1 (inside exit $inside want 0, main checkout exit $outside want 2)"; fail=1; fi
}
native_pair "native mode: inside allowed, main checkout denied"
# A main-checkout denial names the native path.
err="$(printf '{"tool_name":"Write","cwd":"%s","tool_input":{"file_path":"x.md","content":"hi"}}' "$M" \
  | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>&1 >/dev/null)"; got=$?
if [ "$got" = 2 ] && case "$err" in *"For a native task, move into its task worktree first (orchestrator skill, Process ladder)."*) true;; *) false;; esac
then echo "ok   exit 2  main-checkout denial names the Process ladder"
else echo "FAIL exit $got (want 2, stderr '$err')  main-checkout denial names the Process ladder"; fail=1; fi

# Field fixes 2026-11-26: Claude Code memory files are writable from any checkout.
# The allowance is <passwd home>/.claude/projects/<one dir>/memory/..., with the
# home taken from the password database, never from $HOME. The end-to-end cases
# use the real home but only ask the hook for a decision: nothing is written
# there. Every case that needs files under a home uses an injected home in $TMP
# through memory_target(target, home=...), a parameter the hook never sets.
REALHOME="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
MEMP="crew64-guardtest-$$"
memcase() { # expected(True|False) label target [home] [HOME override]
  local exp="$1" label="$2" target="$3" home="${4:-}" envhome="${5:-}" got
  got="$(env ${envhome:+HOME="$envhome"} python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
home = sys.argv[3] or None
print(guard.memory_target(sys.argv[2], home=home))' "$HOOK" "$target" "$home" 2>&1)"
  if [ "$got" = "$exp" ]; then echo "ok   memory_target=$got  $label"
  else echo "FAIL memory_target=$got (want $exp)  $label"; fail=1; fi
}
if python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
sys.exit(1 if guard.inside_repository(sys.argv[2]) else 0)' "$HOOK" "$REALHOME" 2>/dev/null; then
  run 0 "$M" Write "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/memory/note.md\",\"content\":\"hi\"}"       # main checkout
  run 0 "$W" Edit  "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/memory/note.md\",\"old_string\":\"a\",\"new_string\":\"b\"}" # worktree
  run 0 "$M" MultiEdit "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/memory/sub/MEMORY.md\",\"edits\":[]}"   # subdirectory of memory/
  run 2 "$M" Write "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/other/x.md\",\"content\":\"hi\"}"          # not memory/
  run 2 "$W" Write "{\"file_path\":\"$REALHOME/.claude/settings.json\",\"content\":\"{}\"}"                       # settings, not memory
  run 2 "$M" Write "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/memory/../../x.md\",\"content\":\"hi\"}"   # .. segment
  run 2 "$M" Write "{\"file_path\":\"$REALHOME/.claude/projects/memory/x.md\",\"content\":\"hi\"}"               # no project directory
  run 2 "$M" Write "{\"file_path\":\"$REALHOME/.claude/projects/$MEMP/memory\",\"content\":\"hi\"}"              # memory/ itself, not a file in it
else
  echo "skip end-to-end memory cases: the real home is inside a repository"
fi
# $HOME steered into a repository: the hook ignores it (the real home does not match).
mkdir -p "$M/fakehome/.claude/projects/p/memory"
FAKEMEM="$M/fakehome/.claude/projects/p/memory/x.md"
runenv HOME="$M/fakehome" 2 "$M" Write "{\"file_path\":\"$FAKEMEM\",\"content\":\"hi\"}"
runenv HOME="$M/fakehome" 2 "$W" Write "{\"file_path\":\"$FAKEMEM\",\"content\":\"hi\"}"
memcase False "HOME inside a repository, real home differs → not memory" "$FAKEMEM" "" "$M/fakehome"
# Injected home in $TMP (outside any repository).
H="$TMP/home"; mkdir -p "$H/.claude/projects/p/memory" "$H/.claude/projects/q" "$M/memdir"
memcase True  "injected home: memory file" "$H/.claude/projects/p/memory/x.md" "$H"
memcase True  "injected home: nested in memory/" "$H/.claude/projects/p/memory/a/b.md" "$H"
memcase False "injected home: projects/<p>/other" "$H/.claude/projects/p/other/x.md" "$H"
memcase False "injected home: .claude/settings.json" "$H/.claude/settings.json" "$H"
memcase False "injected home: .. segment" "$H/.claude/projects/p/memory/../memory/x.md" "$H"
memcase False "injected home: relative path" ".claude/projects/p/memory/x.md" "$H"
memcase False "injected home: another home's memory" "$TMP/other/.claude/projects/p/memory/x.md" "$H"
ln -s "$M/memdir" "$H/.claude/projects/q/memory"
memcase False "injected home: memory is a symlink into a repository" "$H/.claude/projects/q/memory/x.md" "$H"
mkdir -p "$TMP/elsewhere"; ln -s "$TMP/elsewhere" "$H/.claude/projects/r"
memcase False "injected home: project dir is a symlink out of the home" "$H/.claude/projects/r/memory/x.md" "$H"
# Codex review of 25803ea, blocker 1: a hard link under memory/ aliases a repository file.
printf 'tracked\n' > "$M/tracked.md"; ln "$M/tracked.md" "$H/.claude/projects/p/memory/note.md"
memcase False "injected home: memory file hard-linked to a repository file" "$H/.claude/projects/p/memory/note.md" "$H"
printf 'mine\n' > "$H/.claude/projects/p/memory/existing.md"
memcase True  "injected home: an existing memory file with one link" "$H/.claude/projects/p/memory/existing.md" "$H"
# Blocker 2: resolution errors deny (ELOOP, ENOTDIR, a dangling symlink on the way).
ln -s loop "$H/.claude/projects/p/memory/loop"
memcase False "injected home: a symlink loop under memory/" "$H/.claude/projects/p/memory/loop/x.md" "$H"
mkdir -p "$H/.claude/projects/f"; printf 'file\n' > "$H/.claude/projects/f/memory"
memcase False "injected home: memory is a regular file" "$H/.claude/projects/f/memory/x.md" "$H"
printf 'file\n' > "$H/.claude/projects/p/memory/plain"
memcase False "injected home: an existing file used as a directory" "$H/.claude/projects/p/memory/plain/x.md" "$H"
ln -s "$TMP/missing-target" "$H/.claude/projects/p/memory/dangling"
memcase False "injected home: a dangling symlink on the way" "$H/.claude/projects/p/memory/dangling/x.md" "$H"
memcase True  "injected home: new file in new subdirectories below memory/" "$H/.claude/projects/p/memory/new/dir/x.md" "$H"
# Re-review of 05ec4c0: a target not in normal form is denied, so normalizing
# cannot hide an existing file used as a directory (existing.md exists here).
memcase False "injected home: existing file with a trailing separator" "$H/.claude/projects/p/memory/existing.md/" "$H"
memcase False "injected home: existing file followed by /." "$H/.claude/projects/p/memory/existing.md/." "$H"
memcase False "injected home: existing file followed by //" "$H/.claude/projects/p/memory/existing.md//" "$H"
memcase False "injected home: a doubled separator inside a valid path" "$H/.claude/projects/p//memory/existing.md" "$H"
git -C "$H" init -q 2>/dev/null
memcase False "injected home that is itself a repository" "$H/.claude/projects/p/memory/x.md" "$H"
rm -rf "$H/.git"
# Real home, $HOME pointed elsewhere: the password database still decides.
memcase True  "HOME pointed elsewhere, real-home memory file still allowed" "$REALHOME/.claude/projects/$MEMP/memory/x.md" "" "$TMP/home"
memcase False "HOME pointed elsewhere: that HOME's memory is not allowed" "$H/.claude/projects/p/memory/x.md" "" "$H"


# Fix 22 (2026-12-01): guard.allow_paths in the MAIN checkout's trusted config
# lets the file write tools reach owner-approved paths outside any repository,
# from the main checkout and from a worktree. allowcfg <dir> <json list>.
allowcfg() { mkdir -p "$1/.claude"; python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1])); d["guard"]={"allow_paths": json.loads(sys.argv[3])}
json.dump(d,open(sys.argv[2],"w"))' "$DEFAULTS" "$1/.claude/crew64.json" "$2"; }
# The approved directory must lie outside /tmp and $TMPDIR, which the scratch
# rule already allows: XDG_RUNTIME_DIR, then /dev/shm, with TMPDIR unset here.
saved_tmpdir="${TMPDIR-}"; unset TMPDIR
OUT="$(mktemp -d -p "${XDG_RUNTIME_DIR:-/dev/shm}" guardallow.XXXXXX)"; trap 'rm -rf "$TMP" "$OUT"' EXIT
A="$OUT/approved"; mkdir -p "$A" "$OUT/notapproved"
allowcfg "$M" "[\"$A\"]"
run 0 "$W" Edit  "{\"file_path\":\"$A/map.json\",\"old_string\":\"a\",\"new_string\":\"b\"}"     # worktree, approved path
run 0 "$M" Write "{\"file_path\":\"$A/map.json\",\"content\":\"{}\"}"                              # main checkout, approved path
run 0 "$W" Write "{\"file_path\":\"$A/new/dir/x.json\",\"content\":\"{}\"}"                        # new subdirectories
run 2 "$W" Write "{\"file_path\":\"$OUT/notapproved/x.json\",\"content\":\"{}\"}"                  # not listed
run 2 "$W" Write "{\"file_path\":\"$A/../main/x.md\",\"content\":\"hi\"}"                          # .. segment
run 2 "$W" Write "{\"file_path\":\"$A/./x.json\",\"content\":\"hi\"}"                              # not in normal form
run 2 "$W" Write "{\"file_path\":\"$A\",\"content\":\"hi\"}"                                       # the directory itself
ln -s "$M" "$A/repo"
run 2 "$W" Write "{\"file_path\":\"$A/repo/x.md\",\"content\":\"hi\"}"                             # symlink into a repository
rm -f "$A/repo"
git init -q "$OUT/repo2"; printf 'tracked\n' > "$OUT/repo2/tracked.md"   # same filesystem as $A, so the hard link holds
ln "$OUT/repo2/tracked.md" "$A/linked.md" || { echo "FAIL could not hard-link into the approved directory"; fail=1; }
run 2 "$W" Edit  "{\"file_path\":\"$A/linked.md\",\"old_string\":\"a\",\"new_string\":\"b\"}"     # hard link to a repository file
rm -f "$A/linked.md"
ln -s "$A" "$OUT/approved-link"
run 2 "$W" Write "{\"file_path\":\"$OUT/approved-link/x.json\",\"content\":\"{}\"}"                 # an alias through a symlink is not the listed path (as for memory)
rm -f "$OUT/approved-link"
allowcfg "$M" "[\"$M/sub\"]"; mkdir -p "$M/sub"
run 2 "$W" Write "{\"file_path\":\"$M/sub/x.md\",\"content\":\"hi\"}"                              # an entry inside a repository grants nothing
allowcfg "$M" "[\"$TMP\"]"
run 2 "$W" Write "{\"file_path\":\"$M/x.md\",\"content\":\"hi\"}"                                  # an entry above a repository still excludes the repository
rm -f "$M/.claude/crew64.json"; allowcfg "$W" "[\"$A\"]"
run 2 "$W" Write "{\"file_path\":\"$A/map.json\",\"content\":\"{}\"}"                              # a worktree's own copy is never read
rm -rf "$W/.claude"
# Codex review of PR 51, P1: realpath does not see bind mounts. allow_mounts_ok
# decides from a mount table (point, root, fstype, super options); the cases
# below use fabricated tables, the namespace cases further down real mounts.
mcase() { # expected label real_target real_root json_table
  local got; got="$(python3 -I -c '
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1]); guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
table = json.loads(sys.argv[4]); table = None if table is None else [tuple(r) for r in table]
print(guard.allow_mounts_ok(sys.argv[2], sys.argv[3], table))' "$HOOK" "$3" "$4" "$5" 2>&1)"
  if [ "$got" = "$1" ]; then echo "ok   allow_mounts_ok=$got  $2"; else echo "FAIL allow_mounts_ok=$got (want $1)  $2"; fail=1; fi
}
ROOTFS='["/", "/@", "btrfs", "rw,subvol=/@"]'; HOMEFS='["/home", "/@home", "btrfs", "rw,subvolid=257,subvol=/@home"]'
mcase True  "btrfs subvolume home"                 /home/u/.agents/s/map.json /home/u/.agents/s "[$ROOTFS, $HOMEFS]"
mcase True  "tmpfs at its own root"                /dev/shm/a/x /dev/shm/a '[["/", "/", "ext4", "rw"], ["/dev/shm", "/", "tmpfs", "rw"]]'
mcase False "bind mount at the entry"              /dev/shm/a/x /dev/shm/a '[["/", "/", "ext4", "rw"], ["/dev/shm", "/", "tmpfs", "rw"], ["/dev/shm/a", "/home/u/repo/docs", "ext4", "rw"]]'
mcase False "bind mount below the entry"           /dev/shm/a/m/x /dev/shm/a '[["/", "/", "ext4", "rw"], ["/dev/shm", "/", "tmpfs", "rw"], ["/dev/shm/a/m", "/home/u/repo/docs", "ext4", "rw"]]'
mcase False "file bind-mounted onto the target"    /dev/shm/a/x /dev/shm/a '[["/", "/", "ext4", "rw"], ["/dev/shm", "/", "tmpfs", "rw"], ["/dev/shm/a/x", "/home/u/repo/t.txt", "ext4", "rw"]]'
mcase False "entry inside a bind of a subdirectory" /mnt/b/sub/x /mnt/b/sub '[["/", "/", "ext4", "rw"], ["/mnt/b", "/home/u/repo/docs", "ext4", "rw"]]'
mcase False "btrfs bind below a subvolume"         /mnt/b/sub/x /mnt/b/sub "[$ROOTFS, [\"/mnt/b\", \"/@home/u/repo/docs\", \"btrfs\", \"rw,subvol=/@home\"]]"
mcase True  "a mount elsewhere does not matter"    /dev/shm/a/x /dev/shm/a '[["/", "/", "ext4", "rw"], ["/dev/shm", "/", "tmpfs", "rw"], ["/dev/shm/b", "/home/u/repo", "ext4", "rw"]]'
mcase False "unreadable mount table"               /dev/shm/a/x /dev/shm/a 'null'
# Codex review cycle 2: mountinfo escapes spaces and backslashes as \ooo in the
# root field and inside option values; both sides are decoded before comparing.
pcase() { # expected label mountinfo-line
  local got; got="$(python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1]); guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
row = guard._parse_mountinfo_line(sys.argv[2])
print(row is not None and guard.allow_mounts_ok(row[0] + "/u/x", row[0] + "/u", [row]))' "$HOOK" "$3" 2>&1)"
  if [ "$got" = "$1" ]; then echo "ok   parsed allow=$got  $2"; else echo "FAIL parsed allow=$got (want $1)  $2"; fail=1; fi
}
pcase True  "btrfs subvolume with a space"     '137 33 0:30 /@my\040home /home rw,relatime shared:1 - btrfs /dev/sdb2 rw,subvolid=257,subvol=/@my\040home'
pcase True  "btrfs subvolume with a backslash" '137 33 0:30 /@a\134b /home rw,relatime shared:1 - btrfs /dev/sdb2 rw,subvol=/@a\134b'
pcase True  "plain btrfs subvolume"            '137 33 0:30 /@home /home rw,relatime shared:1 - btrfs /dev/sdb2 rw,subvol=/@home'
pcase False "btrfs bind of a subdirectory"     '137 33 0:30 /@home/u/repo /home rw,relatime shared:1 - btrfs /dev/sdb2 rw,subvol=/@home'
pcase True  "mount point with a space"         '140 33 0:50 / /mnt/a\040b rw shared:1 - tmpfs tmpfs rw'
# Real bind mounts in an unprivileged user and mount namespace, where available.
if unshare -rm true 2>/dev/null; then
  mkdir -p "$M/docs"; printf 'tracked\n' > "$M/docs/tracked.txt"
  allowcfg "$M" "[\"$A\"]"
  ns() { # expected label target mount-setup
    local got; got="$(unshare -rm sh -c "$4 && printf '{\"tool_name\":\"Edit\",\"cwd\":\"%s\",\"tool_input\":{\"file_path\":\"%s\",\"old_string\":\"a\",\"new_string\":\"b\"}}' '$W' '$3' | ORCHESTRATOR_GUARD= python3 -I '$HOOK' 2>/dev/null; echo \$?")"
    if [ "$got" = "$1" ]; then echo "ok   exit $got  [namespace] $2"; else echo "FAIL exit $got (want $1)  [namespace] $2"; fail=1; fi
  }
  mkdir -p "$A/mounted"
  ns 2 "repository directory bind-mounted below the entry" "$A/mounted/tracked.txt" "mount --bind '$M/docs' '$A/mounted'"
  ns 2 "repository directory bind-mounted onto the entry"  "$A/tracked.txt"         "mount --bind '$M/docs' '$A'"
  ns 0 "no mounts: the same path is allowed"               "$A/mounted/new.txt"     "true"
  rmdir "$A/mounted"
  rm -f "$M/.claude/crew64.json"
else
  echo "skip namespace mount cases: unshare -rm is not available"
fi
[ -n "$saved_tmpdir" ] && export TMPDIR="$saved_tmpdir"

# Decision 0014 (2026-12-14): sync commands in the main checkout, behind
# guard.sync_commands (on by default). Each case names the form it proves.
sync() { # expected_exit label command
  local exp="$1" label="$2" cmd="$3" input got
  input="$(python3 -I -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$cmd")"
  printf '{"tool_name":"Bash","cwd":"%s","tool_input":%s}' "$M" "$input" \
    | ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>/dev/null; got=$?
  if [ "$got" = "$exp" ]; then echo "ok   exit $got  sync: $label"
  else echo "FAIL exit $got (want $exp)  sync: $label  [$cmd]"; fail=1; fi
}
git init -q --bare "$TMP/upstream.git"
git -C "$M" remote add origin "$TMP/upstream.git"; git -C "$M" remote add backup "$TMP/upstream.git"
cur="$(git -C "$M" symbolic-ref --short HEAD)"
git -C "$M" config "branch.$cur.remote" origin; git -C "$M" config "branch.$cur.merge" "refs/heads/$cur"
rm -f "$M/.claude/crew64.json"
sync_allowed() { # the five forms; all must allow
  sync 0 "fetch" 'git fetch'
  sync 0 "fetch --prune" 'git fetch --prune'
  sync 0 "fetch -p" 'git fetch -p'
  sync 0 "fetch origin" 'git fetch origin'
  sync 0 "fetch --prune --tags -q backup" 'git fetch --prune --tags -q backup'
  sync 0 "fetch --all --verbose" 'git fetch --all --verbose'
  sync 0 "pull --ff-only" 'git pull --ff-only'
  sync 0 "pull --ff-only --quiet" 'git pull --ff-only --quiet'
  sync 0 "branch -d one branch" 'git branch -d sky64/done'
  sync 0 "branch --delete several branches" 'git branch --delete a b c'
  sync 0 "remote prune origin" 'git remote prune origin'
  sync 0 "remote prune --dry-run origin backup" 'git remote prune --dry-run origin backup'
  sync 0 "worktree prune" 'git worktree prune'
  sync 0 "worktree prune -n -v" 'git worktree prune -n -v'
  sync 0 "chain fetch --prune && pull --ff-only" 'git fetch --prune && git pull --ff-only'
}
sync_allowed
# Near misses: every one denies.
sync 2 "pull without --ff-only" 'git pull'
sync 2 "pull --rebase" 'git pull --rebase'
sync 2 "pull --ff-only --rebase" 'git pull --ff-only --rebase'
sync 2 "pull --ff-only -r" 'git pull --ff-only -r'
sync 2 "pull --ff-only origin main" 'git pull --ff-only origin main'
sync 2 "pull --ff-only origin" 'git pull --ff-only origin'
sync 2 "pull --ff-only --autostash" 'git pull --ff-only --autostash'
sync 2 "pull --ff-only --no-ff" 'git pull --ff-only --no-ff'
sync 2 "pull --ff-only --squash" 'git pull --ff-only --squash'
sync 2 "pull --ff-only --strategy=ours" 'git pull --ff-only --strategy=ours'
sync 2 "pull --ff-only=yes" 'git pull --ff-only=yes'
sync 2 "fetch with a refspec onto a local branch" 'git fetch origin +refs/heads/x:refs/heads/main'
sync 2 "fetch origin main" 'git fetch origin main'
sync 2 "fetch a URL" 'git fetch https://example.invalid/r.git'
sync 2 "fetch a path" "git fetch $TMP/upstream.git"
sync 2 "fetch an unconfigured remote name" 'git fetch upstream'
sync 2 "fetch --upload-pack=x" 'git fetch --upload-pack=x origin'
sync 2 "fetch --upload-pack x" 'git fetch --upload-pack x'
sync 2 "fetch --force" 'git fetch --force'
sync 2 "fetch -f" 'git fetch -f'
sync 2 "fetch --recurse-submodules" 'git fetch --recurse-submodules'
sync 2 "fetch --refmap=x" 'git fetch --refmap=x origin'
sync 2 "fetch --depth=1" 'git fetch --depth=1'
sync 2 "fetch --unshallow" 'git fetch --unshallow'
sync 2 "fetch --update-head-ok" 'git fetch --update-head-ok'
sync 2 "fetch -u" 'git fetch -u'
sync 2 "fetch --prune-tags" 'git fetch --prune-tags'
sync 2 "fetch --prune=yes" 'git fetch --prune=yes'
sync 2 "fetch -- origin" 'git fetch -- origin'
sync 2 "fetch combined short flags -pq" 'git fetch -pq'
sync 2 "branch -D" 'git branch -D x'
sync 2 "branch -d -f" 'git branch -d -f x'
sync 2 "branch -df" 'git branch -df x'
sync 2 "branch -d --force" 'git branch -d --force x'
sync 2 "branch --delete --force" 'git branch --delete --force x'
sync 2 "branch -d -r" 'git branch -d -r origin/x'
sync 2 "branch -m" 'git branch -m a b'
sync 2 "branch -M" 'git branch -M a b'
sync 2 "branch -c" 'git branch -c a b'
sync 2 "branch -C" 'git branch -C a b'
sync 2 "branch -d without a branch" 'git branch -d'
sync 2 "branch -d -- x" 'git branch -d -- x'
sync 2 "remote prune with an unknown remote" 'git remote prune upstream'
sync 2 "remote prune with a URL" 'git remote prune https://example.invalid/r.git'
sync 2 "remote prune without a remote" 'git remote prune'
sync 2 "remote remove" 'git remote remove origin'
sync 2 "remote prune --verbose" 'git remote prune --verbose origin'
sync 2 "worktree prune --expire now" 'git worktree prune --expire now'
sync 2 "worktree prune --expire=now" 'git worktree prune --expire=now'
sync 2 "worktree prune with a positional" 'git worktree prune x'
sync 2 "worktree remove" 'git worktree remove ../x'
sync 2 "merge --ff-only" 'git merge --ff-only origin/main'
sync 2 "reset --hard" 'git reset --hard origin/main'
sync 2 "chain fetch && reset --hard" 'git fetch && git reset --hard origin/main'
sync 2 "checkout" 'git checkout main'
sync 2 "switch" 'git switch main'
sync 2 "restore" 'git restore .'
sync 2 "clean" 'git clean -fd'
sync 2 "push" 'git push origin main'
sync 2 "commit" 'git commit -m x'
sync 2 "fetch inside command substitution" 'echo $(git fetch)'
sync 2 "fetch with output redirect to a file" 'git fetch > out.txt'
# Requirement 1: no git global options before the subcommand.
sync 2 "-c core.sshCommand before fetch" 'git -c core.sshCommand=evil fetch'
sync 2 "-c alias before pull" 'git -c alias.pull=reset pull --ff-only'
sync 2 "-C another repo before branch -d" "git -C $TMP/other branch -d x"
sync 2 "--git-dir before pull" 'git --git-dir=.git pull --ff-only'
sync 2 "--git-dir with a separate value before fetch" 'git --git-dir .git fetch'
sync 2 "--work-tree before pull" 'git --work-tree=. pull --ff-only'
sync 2 "--exec-path before fetch" 'git --exec-path=/tmp fetch'
sync 2 "--config-env before fetch" 'git --config-env=core.sshCommand=X fetch'
sync 2 "--no-pager before fetch" 'git --no-pager fetch'
sync 2 "-C before remote prune" 'git -C . remote prune origin'
sync 2 "-c before worktree prune" 'git -c gc.worktreePruneExpire=now worktree prune'
# Requirement 2: no environment assignments or command wrappers in front.
sync 2 "GIT_SSH_COMMAND= before fetch" 'GIT_SSH_COMMAND=evil git fetch'
sync 2 "GIT_DIR= before branch -d" 'GIT_DIR=/x git branch -d x'
sync 2 "GIT_CONFIG_COUNT= before pull" 'GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=alias.pull GIT_CONFIG_VALUE_0=reset git pull --ff-only'
sync 2 "env before fetch" 'env GIT_SSH_COMMAND=evil git fetch'
sync 2 "sudo before fetch" 'sudo git fetch'
sync 2 "command before fetch" 'command git fetch'
sync 2 "a git that is not plain git" './git fetch'
sync 2 "an absolute git path" '/usr/bin/git fetch'
# The shell state of the same command must not change around a sync form.
sync 2 "cd elsewhere before branch -d" "cd $TMP/other && git branch -d x"
sync 2 "export before fetch" 'export GIT_SSH_COMMAND=evil; git fetch'
sync 2 "bare assignment before fetch" 'GIT_DIR=/x; git fetch'
sync 2 "source before pull" 'source ./env.sh; git pull --ff-only'
sync 2 "pushd before worktree prune" "pushd $TMP/other; git worktree prune"
sync 2 "a function named git before fetch" 'git() { command git reset --hard; }; git fetch'
sync 2 "function keyword shadowing git" 'function git { true; }; git fetch'
# Repository config decides where fetch, pull and remote prune write (Codex
# review of PR 52, b080cf3): a mapping outside refs/remotes/, a mirror remote,
# pruneTags, or a legacy remotes/ or branches/ file denies all three.
syncgit() { git -C "$M" "$@"; }
sync_remote_forms_deny() { # label
  local c
  for c in 'git fetch' 'git fetch --prune origin' 'git pull --ff-only' 'git remote prune origin'; do
    sync 2 "$1: $c" "$c"
  done
  sync 0 "$1: branch -d unaffected" 'git branch -d x'
}
syncgit config --add remote.origin.fetch '+refs/heads/*:refs/heads/*'
sync_remote_forms_deny "fetch refspec into refs/heads"
syncgit config --unset-all remote.origin.fetch; syncgit config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
syncgit config remote.backup.mirror true
sync_remote_forms_deny "mirror remote"
syncgit config --unset remote.backup.mirror
syncgit config fetch.pruneTags true
sync_remote_forms_deny "fetch.pruneTags"
syncgit config --unset fetch.pruneTags; syncgit config remote.origin.pruneTags true
sync_remote_forms_deny "remote.origin.pruneTags"
syncgit config --unset remote.origin.pruneTags
mkdir -p "$M/.git/remotes"; printf 'URL: %s\nPull: refs/heads/main:refs/heads/main\n' "$TMP/upstream.git" > "$M/.git/remotes/legacy"
sync_remote_forms_deny "legacy .git/remotes file"
rm -rf "$M/.git/remotes"; mkdir -p "$M/.git/branches"; printf '%s\n' "$TMP/upstream.git" > "$M/.git/branches/legacy"
sync_remote_forms_deny "legacy .git/branches file"
rm -f "$M/.git/branches/legacy"
syncgit config remote.backup.fetch '^refs/heads/skip'
sync 0 "a negative refspec is fine" 'git fetch --prune'
syncgit config --unset remote.backup.fetch
# pull --ff-only follows the current branch's upstream; it must name a configured remote.
syncgit config "branch.$cur.remote" .; syncgit config "branch.$cur.merge" refs/heads/wt
sync 2 "pull --ff-only with a local upstream (branch.<cur>.remote=.)" 'git pull --ff-only'
syncgit config "branch.$cur.remote" https://example.invalid/r.git
sync 2 "pull --ff-only with a URL upstream" 'git pull --ff-only'
syncgit config --unset "branch.$cur.remote"
sync 2 "pull --ff-only without an upstream" 'git pull --ff-only'
syncgit config "branch.$cur.remote" origin; syncgit config "branch.$cur.merge" "refs/heads/$cur"
sync 0 "pull --ff-only with origin as upstream" 'git pull --ff-only'
# Read-only git with wrappers and global options is unchanged.
sync 0 "env before status (read-only, unchanged)" 'env git status'
sync 0 "-C before log (read-only, unchanged)" 'git -C . log --oneline -1'
sync 0 "fetch then status" 'git fetch --prune && git status --short'
# Correction cycle 1 (Codex review of c4c60e4): the allowance reads the raw
# command text, because Bash expands and interprets it after the hook.
# Blocker 1: every token of a sync command must be literal for Bash.
sync 2 "expansion into a force flag: branch -d \${missing:--D}" 'git branch -d ${missing:--D} victim'
sync 2 "expansion: branch -d \$x" 'git branch -d $x'
sync 2 "expansion: branch -d \"\$x\"" 'git branch -d "$x"'
sync 2 "ANSI-C quoting: branch -d \$'\\x2dD'" "git branch -d \$'\\x2dD' victim"
sync 2 "glob operand: branch -d vic*" 'git branch -d vic*'
sync 2 "glob operand: branch -d vic?im" 'git branch -d vic?im'
sync 2 "glob operand: branch -d [v]ictim" 'git branch -d [v]ictim'
sync 2 "brace expansion: branch -d {a,-D}" 'git branch -d {a,-D} victim'
sync 2 "tilde: fetch ~" 'git fetch ~'
sync 2 "backslash-escaped flag: branch -d \\-D" 'git branch -d \-D victim'
sync 2 "double-quoted flag: branch -d \"-D\"" 'git branch -d "-D" victim'
sync 2 "single-quoted flag: branch -d '--force'" "git branch -d '--force' victim"
sync 2 "quoted remote: fetch \"origin\"" 'git fetch "origin"'
sync 2 "history expansion: fetch !!" 'git fetch !!'
sync 2 "comment: fetch # x" 'git fetch # x'
sync 2 "expansion in another git segment" 'git log ${PATH:=/tmp/evil} && git fetch'
sync 2 "process substitution" 'git fetch <(true)'
# Blocker 2: every other segment, operator and redirect must be on the allow lists.
sync 2 "printf -v PATH before fetch" 'printf -v PATH %s /tmp/evil; git fetch'
sync 2 "read -r PATH before fetch" 'read -r PATH < /tmp/path; git fetch'
sync 2 "mapfile before fetch" 'mapfile -t PATH < /tmp/path; git fetch'
sync 2 "declare before fetch" 'declare PATH=/tmp/evil; git fetch'
sync 2 "let before fetch" 'let x=1; git fetch'
sync 2 "getopts before fetch" 'getopts a PATH; git fetch'
sync 2 "cd before fetch" 'cd /tmp; git fetch'
sync 2 "echo before fetch (not a filter)" 'echo x; git fetch'
sync 2 "function definition: git ( ) ( ... )" 'git ( ) ( printf ran > /tmp/function-marker ) ; git fetch'
sync 2 "function definition: git () ( ... )" 'git () ( true ); git fetch'
sync 2 "function definition: git() { ...; }" 'git() { true; }; git fetch'
sync 2 "function definition: function git ( )" 'function git ( ) { true; }; git fetch'
sync 2 "function definition: function git" 'function git { true; }; git fetch'
sync 2 "subshell around fetch" '(git fetch)'
sync 2 "here-document into fetch" $'git fetch <<EOF\nx\nEOF'
sync 2 "here-string into fetch" 'git fetch <<< x'
sync 2 "input redirect on fetch" 'git fetch < /tmp/x'
sync 2 "background fetch" 'git fetch &'
sync 2 "pipe into tee" 'git fetch 2>&1 | tee /tmp/x'
sync 2 "filter before a pipe" 'tail -5 && git fetch'
sync 2 "output redirect to /tmp on fetch" 'git fetch > /tmp/fetch.log'
sync 2 "redirect without a space: fetch>/dev/null" 'git fetch>/dev/null'
sync 2 "non-read-only git segment" 'git fetch && git tag x'
sync 2 "global option on a read-only git segment" 'git fetch && git -C /tmp status'
sync 2 "carriage return" $'git fetch\r'
# The allowance itself rejects keyword forms. The base hook (83fcc11) already
# allows "{ git push; }" and "if ...; then git push; fi" because the first word
# hides the command; that pre-existing gap is out of this change's scope, so
# these cases test sync_command_ok directly instead of the hook's exit code.
python3 -I - "$HOOK" "$M" <<'PYEOF' || fail=1
import importlib.util, sys
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
guard = importlib.util.module_from_spec(spec); spec.loader.exec_module(guard)
ctx = guard.SyncContext(True, sys.argv[2])
cases = {
    "brace group around fetch": "{ git fetch; }",
    "if around fetch": "if true; then git fetch; fi",
    "while around fetch": "while false; do git fetch; done",
    "negation before fetch": "! git fetch",
    "time before fetch": "time git fetch",
    "coproc fetch": "coproc git fetch",
    "subshell around fetch": "(git fetch)",
}
for label, cmd in cases.items():
    ok = guard.sync_command_ok(cmd, ctx)
    print(("FAIL" if ok else "ok  ") + "  sync_command_ok rejects: " + label)
    if ok:
        sys.exit(1)
for label, cmd in {"fetch": "git fetch", "fetch && pull": "git fetch --prune && git pull --ff-only"}.items():
    ok = guard.sync_command_ok(cmd, ctx)
    print(("ok  " if ok else "FAIL") + "  sync_command_ok accepts: " + label)
    if not ok:
        sys.exit(1)
PYEOF
# What stays allowed.
sync 0 "fetch piped to tail" 'git fetch --prune 2>&1 | tail -5'
sync 0 "fetch piped to head and grep" 'git fetch -v 2>&1 | grep origin | head -3'
sync 0 "fetch quiet to /dev/null" 'git fetch -q >/dev/null 2>&1'
sync 0 "fetch errors to /dev/null" 'git fetch 2>/dev/null'
sync 0 "newline-separated sync forms" $'git fetch --prune\ngit pull --ff-only'
sync 0 "fetch; log" 'git fetch; git log --oneline -3'
sync 0 "fetch || status" 'git fetch || git status'
# End-to-end (Codex review of c4c60e4): ask the hook about the exact command
# in a throwaway repository, then run allowed commands with bash -c and check
# that they did what the decision assumed. Local paths only, no network.
e2e_hook() { # cwd command -> hook exit code
  local input
  input="$(python3 -I -c 'import json,sys; print(json.dumps({"command": sys.argv[1]}))' "$2")"
  printf '{"tool_name":"Bash","cwd":"%s","tool_input":%s}' "$1" "$input" \
    | env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 ORCHESTRATOR_GUARD= python3 -I "$HOOK" 2>/dev/null
}
e2e_run() { # cwd command: run as Bash would, with the clean git config
  (cd "$1" && env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 bash --noprofile --norc -c "$2") >/dev/null 2>&1
}
e2e_check() { # label condition...
  local label="$1"; shift
  if "$@"; then echo "ok   e2e: $label"; else echo "FAIL e2e: $label"; fail=1; fi
}
e2e_expect() { # expected_exit label cwd command
  local got; e2e_hook "$3" "$4"; got=$?
  if [ "$got" = "$1" ]; then echo "ok   exit $got  e2e: $2"
  else echo "FAIL exit $got (want $1)  e2e: $2  [$4]"; fail=1; fi
}
E="$(mktemp -d)"
(
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  git init -q --bare -b main "$E/up.git"
  git init -q -b main "$E/seed" && git -C "$E/seed" commit -q --allow-empty -m base
  git -C "$E/seed" push -q "$E/up.git" main
  git clone -q "$E/up.git" "$E/repo"
  git -C "$E/repo" branch merged
  for b in victim victim2; do
    git -C "$E/repo" checkout -q -b "$b" && git -C "$E/repo" commit -q --allow-empty -m "unmerged $b"
  done
  git -C "$E/repo" checkout -q main
  git -C "$E/seed" commit -q --allow-empty -m upstream && git -C "$E/seed" push -q "$E/up.git" main
  mkdir "$E/evil"
  printf '#!/bin/sh\n: > %s/evil-ran\n' "$E" > "$E/evil/git"; chmod +x "$E/evil/git"
  printf '%s\n' "$E/evil" > "$E/path"
)
R="$E/repo"
has_branch() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$R" rev-parse -q --verify "refs/heads/$1" >/dev/null; }
no_branch() { ! has_branch "$1"; }
no_file() { [ ! -e "$1" ]; }
# Blocker 1: the expansion would have force-deleted an unmerged branch.
e2e_expect 2 "branch -d \${missing:--D} victim is denied" "$R" 'git branch -d ${missing:--D} victim'
e2e_run "$R" 'git branch -d ${missing:--D} victim2'
e2e_check "the denied form really force-deletes under bash (victim2 gone)" no_branch victim2
e2e_expect 0 "plain branch -d victim is allowed" "$R" 'git branch -d victim'
e2e_run "$R" 'git branch -d victim'
e2e_check "allowed branch -d leaves the unmerged branch" has_branch victim
e2e_expect 0 "branch -d merged is allowed" "$R" 'git branch -d merged'
e2e_run "$R" 'git branch -d merged'
e2e_check "allowed branch -d deletes the merged branch" no_branch merged
# Blocker 2: PATH set by a builtin would run another git.
e2e_expect 2 "printf -v PATH before fetch is denied" "$R" "printf -v PATH %s $E/evil; git fetch"
e2e_expect 2 "read -r PATH before fetch is denied" "$R" "read -r PATH < $E/path; git fetch"
e2e_run "$R" "read -r PATH < $E/path; git fetch"
e2e_check "the denied form really runs the other git" test -e "$E/evil-ran"
rm -f "$E/evil-ran"
e2e_expect 2 "git ( ) ( ... ) function definition is denied" "$R" "git ( ) ( printf ran > $E/function-marker ) ; git fetch"
e2e_run "$R" "git ( ) ( printf ran > $E/function-marker ) ; git fetch"
e2e_check "the denied form really calls the function" test -e "$E/function-marker"
e2e_expect 0 "fetch --prune && pull --ff-only is allowed" "$R" 'git fetch --prune && git pull --ff-only'
e2e_run "$R" 'git fetch --prune && git pull --ff-only'
e2e_check "allowed sync ran the real git (main fast-forwarded to origin/main)" \
  test "$(GIT_CONFIG_GLOBAL=/dev/null git -C "$R" rev-parse main)" = "$(GIT_CONFIG_GLOBAL=/dev/null git -C "$E/up.git" rev-parse main)"
e2e_check "allowed sync did not run the other git" no_file "$E/evil-ran"
e2e_expect 0 "fetch --prune 2>&1 | tail -5 is allowed" "$R" 'git fetch --prune 2>&1 | tail -5'
e2e_run "$R" 'git fetch --prune 2>&1 | tail -5'
e2e_check "allowed piped fetch did not run the other git" no_file "$E/evil-ran"
rm -rf "$E"
# Requirement 3: guard.sync_commands false turns every form off.
synccfg() { mkdir -p "$M/.claude"; python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1])); d["guard"]=json.loads(sys.argv[3])
json.dump(d,open(sys.argv[2],"w"))' "$DEFAULTS" "$M/.claude/crew64.json" "$1"; }
sync_denied_all() { # label
  local c
  for c in 'git fetch' 'git fetch --prune origin' 'git pull --ff-only' 'git branch -d x' \
           'git remote prune origin' 'git worktree prune'; do
    sync 2 "$1: $c" "$c"
  done
}
synccfg '{"sync_commands": false}'
sync_denied_all "config key false"
synccfg '{"sync_commands": "yes"}'
sync_denied_all "config key not a boolean"
synccfg '[]'
sync_denied_all "guard section not an object"
printf 'not json' > "$M/.claude/crew64.json"
sync_denied_all "malformed config"
synccfg '{"sync_commands": true}'; sed -i 's/"version": 1/"version": 2/' "$M/.claude/crew64.json"
sync_denied_all "wrong-version config"
rm -f "$M/.claude/crew64.json"; mkdir -p "$M/.claude/crew64.json"
sync_denied_all "unreadable config (a directory)"
rmdir "$M/.claude/crew64.json"
synccfg '{"sync_commands": true}'
sync 0 "config key true: fetch" 'git fetch --prune'
synccfg '{"allow_paths": []}'
sync 0 "guard section without the key: pull --ff-only" 'git pull --ff-only'
rm -f "$M/.claude/crew64.json"
sync 0 "no config file: worktree prune" 'git worktree prune'
# A config of an unregistered checkout is ignored: the defaults apply (on).
M3="$TMP/main3"; git init -q "$M3" && git -C "$M3" -c user.name=t -c user.email=t@x commit -q --allow-empty -m init
mkdir -p "$M3/.claude"; python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1])); d["guard"]={"sync_commands": False}
json.dump(d,open(sys.argv[2],"w"))' "$DEFAULTS" "$M3/.claude/crew64.json"
run 0 "$M3" Bash '{"command":"git worktree prune"}'                            # unregistered config ignored: default on
# Worktree behaviour is unchanged: Bash is not checked there.
run 0 "$W" Bash '{"command":"git -c x=y pull --rebase origin main"}'
# The remote check fails closed when git cannot list remotes.
printf '{"tool_name":"Bash","cwd":"%s","tool_input":{"command":"git fetch origin"}}' "$M" \
  | env ORCHESTRATOR_GUARD= PATH=/nonexistent "$(command -v python3)" -I "$HOOK" 2>/dev/null; got=$?
[ "$got" = 2 ] && echo "ok   exit 2  sync: remote check without git denies" || { echo "FAIL exit $got (want 2) sync: remote check without git"; fail=1; }

printf '{"tool_name":"Write","cwd":"%s","tool_input":{}}' "$M" | ORCHESTRATOR_GUARD=off python3 -I "$HOOK" 2>/dev/null \
  && echo "ok   override ORCHESTRATOR_GUARD=off allows" || { echo "FAIL override"; fail=1; }
exit $fail
