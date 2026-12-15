#!/usr/bin/env bash
# Test for tools/crew64_config.py, the reader of .claude/crew64.json.
# Runs against a throwaway repo and a worktree. Exit 0 = all pass.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MOD="$ROOT/tools/crew64_config.py"
DEFAULTS="$ROOT/config/crew64.defaults.json"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"; : > "$GIT_CONFIG_GLOBAL"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
unset CREW64_FEATURE_BOT_IDENTITY CREW64_FEATURE_NATIVE_WORKTREE_ACCESS CREW64_THIS_HOST
git config --global --add crew64.trustedRoot "$TMP/main"
git -C "$TMP" init -q main && git -C "$TMP/main" commit -q --allow-empty -m init
git -C "$TMP/main" worktree add -q "$TMP/wt" -b wt
M="$TMP/main"; W="$TMP/wt"
fail=0
ok()   { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fail=1; }
run()  { (cd "$1" && shift && python3 -I "$MOD" "$@" 2>&1); }
is()   { # <label> <expected> <actual>
  [ "$2" = "$3" ] && ok "$1" || bad "$1: expected '$2', got '$3'"; }
write() { mkdir -p "$M/.claude"; printf '%s\n' "$1" > "$M/.claude/crew64.json"; }

# No config: the shipped defaults.
is "no config: bot off"               false "$(run "$M" get features.bot_identity)"
is "no config: worktree access on"    true  "$(run "$M" get features.native_worktree_access)"
is "no config: worktree root default" "~/orca/workspaces" "$(run "$M" get platform.worktree_root)"
is "no config: this_host none"        none  "$(run "$M" get this_host)"

# A config in the main checkout governs the main checkout and its worktrees.
write '{"version":1,"features":{"bot_identity":true},"platform":{"kind":"orca","hosts":{"box":{"hostnames":["Thisbox.example.com"],"dsh_profiles":{"0":"small","1":"big"}}}}}'
is "main checkout reads the file"     true  "$(run "$M" get features.bot_identity)"
is "worktree reads the main checkout" true  "$(run "$W" get features.bot_identity)"
is "absent switch reads the default"  true  "$(run "$M" get features.native_worktree_access)"
is "absent key reads the default"     "~/orca/workspaces" "$(run "$M" get platform.worktree_root)"
is "nested value prints as JSON"      '{"0": "small", "1": "big"}' "$(run "$M" get platform.hosts.box.dsh_profiles)"
is "this_host forced by environment"  box   "$(CREW64_THIS_HOST=box run "$M" get this_host)"
is "this_host forced to unknown key"  none  "$(CREW64_THIS_HOST=nope run "$M" get this_host)"
out="$(cd "$M" && python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import crew64_config as c
print(c.this_host(c.load_config(sys.argv[2]), env={}, hostname="thisbox"))' "$ROOT/tools" "$M")"
is "this_host matches the short hostname" box "$out"

# A worktree's own copy governs nothing.
mkdir -p "$W/.claude" && printf '{"version":1,"features":{"bot_identity":false}}\n' > "$W/.claude/crew64.json"
is "worktree copy is ignored"         true  "$(run "$W" get features.bot_identity)"

# Environment beats the file.
is "environment off beats the file"   false "$(CREW64_FEATURE_BOT_IDENTITY=off run "$M" get features.bot_identity)"
write '{"version":1,"features":{"bot_identity":false}}'
is "environment on beats the file"    true  "$(CREW64_FEATURE_BOT_IDENTITY=on run "$M" get features.bot_identity)"

# A wrong type or wrong version falls back to the default.
write '{"version":1,"features":{"bot_identity":"yes"}}'
is "wrong type reads the default"     false "$(run "$M" get features.bot_identity)"
write '{"version":2,"features":{"bot_identity":true}}'
is "wrong version reads the default"  false "$(run "$M" get features.bot_identity)"

# An unregistered checkout is not trusted.
write '{"version":1,"features":{"bot_identity":true}}'
git config --global --unset-all crew64.trustedRoot
is "unregistered checkout: defaults"  false "$(run "$M" get features.bot_identity)"
git config --global --add crew64.trustedRoot "$M"

# Unknown keys.
out="$(run "$M" get features.nope)"; rc=$?
[ "$rc" = 1 ] && ok "unknown feature exits 1" || bad "unknown feature: rc=$rc out=$out"
out="$(run "$M" get no.such.key)"; rc=$?
[ "$rc" = 1 ] && ok "unknown key exits 1" || bad "unknown key: rc=$rc out=$out"

# check
chk() { printf '%s\n' "$2" > "$TMP/c.json"; out="$(run "$M" check "$TMP/c.json")"; rc=$?
  if [ "$3" = ok ]; then [ "$rc" = 0 ] && [ -z "$out" ] && ok "check accepts $1" || bad "check $1: rc=$rc out=$out"
  else [ "$rc" = 1 ] && case "$out" in *"$3"*) ok "check rejects $1";; *) bad "check $1: out=$out";; esac || bad "check $1: rc=$rc"; fi; }
out="$(run "$M" check "$DEFAULTS")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "check accepts the shipped defaults" || bad "check defaults: rc=$rc out=$out"
chk "a file with only a version"   '{"version":1}' ok
chk "keys from older versions"     '{"version":1,"features":{"bot_identity":true,"model_ladder":true,"metering":"none"},"limits":{"review_cycles":2},"models":{"x":1},"gateway":{"kind":"none"},"platform":{"kind":"orca","hosts":{}}}' ok
chk "a wrong version"              '{"version":2}' "version must be 1"
chk "a non-object"                 '[]' "not a JSON object"
chk "a non-boolean switch"         '{"version":1,"features":{"bot_identity":"yes"}}' "features.bot_identity must be true or false"
chk "hosts that are not an object" '{"version":1,"platform":{"hosts":[]}}' "platform.hosts must be an object"
chk "bad hostnames"                '{"version":1,"platform":{"hosts":{"a":{"hostnames":[]}}}}' "hostnames must be a list"
chk "an empty worktree root"       '{"version":1,"platform":{"worktree_root":" "}}' "worktree_root must be a path"
out="$(run "$M" check "$TMP/missing.json")"; rc=$?
[ "$rc" = 1 ] && ok "check fails on a missing file" || bad "check missing: rc=$rc out=$out"

exit $fail
