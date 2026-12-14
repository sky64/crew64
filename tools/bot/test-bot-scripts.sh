#!/usr/bin/env bash
# Unit test for tools/bot: the identity comes from the user's git config
# (crew64.bot.*) and the repo's features.bot_identity switch (decision 0005).
# Runs in a throwaway HOME with a fake gh. Exit 0 = all pass.
set -u
BOT="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$BOT/../.." && pwd)"
DEFAULTS="$ROOT/config/crew64.defaults.json"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME/.local/bin" "$TMP/bin"
export XDG_CONFIG_HOME="$HOME/.config"
mkdir -p "$XDG_CONFIG_HOME/git"; export GIT_CONFIG_GLOBAL="$XDG_CONFIG_HOME/git/config"; : > "$GIT_CONFIG_GLOBAL"   # the file the install script writes its includeIf rules to
git config --global user.name Owner; git config --global user.email owner@x
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${GH_TOKEN:-no-token}"\n' > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
R="$TMP/repo"; git init -q "$R" && git -C "$R" -c user.name=t -c user.email=t@x commit -q --allow-empty -m init
git config --global --add crew64.trustedRoot "$R"   # decision 0005: the switch is read only from a registered root
fail=0
ok()  { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
switch() { mkdir -p "$R/.claude"; python3 -I -c '
import json,sys
d=json.load(open(sys.argv[1])); d["features"]["bot_identity"]=(sys.argv[3]=="true")
json.dump(d,open(sys.argv[2],"w"))' "$DEFAULTS" "$R/.claude/crew64.json" "$1"; }

# 1. no keys yet, switch on → refuse naming the missing key
switch true
err="$(cd "$R" && "$BOT/gh-bot" x 2>&1 >/dev/null)"; rc=$?
[ "$rc" = 1 ] && case "$err" in *crew64.bot.name*) true;; *) false;; esac && ok "gh-bot without keys refuses, names crew64.bot.name" || bad "no keys: rc=$rc err=$err"

# 2. install writes the keys; second run is idempotent
out1="$("$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" 2>&1)"; rc1=$?
out2="$("$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" 2>&1)"; rc2=$?
[ "$rc1" = 0 ] && [ "$rc2" = 0 ] && case "$out2" in *"already present"*) true;; *) false;; esac && ok "install runs twice, second says already present" || bad "install: rc1=$rc1 rc2=$rc2 out2=$out2"
got="$(git config --global --get crew64.bot.tokenCommand)"
[ "$got" = "echo tok-1" ] && ok "crew64.bot.tokenCommand in global git config" || bad "tokenCommand: '$got'"
grep -q 'name = B' "$XDG_CONFIG_HOME/git/orca-bot.gitconfig" && ok "orca-bot.gitconfig takes user.name from --name" || bad "orca-bot.gitconfig user.name"

# 2a. decision 0006: legacy aidev.bot.* keys are removed when the installer writes crew64.bot.*
git config --global aidev.bot.name Legacy; git config --global aidev.bot.tokenCommand "echo legacy"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1
[ -z "$(git config --global --get aidev.bot.name)" ] && [ -z "$(git config --global --get aidev.bot.tokenCommand)" ] && [ "$(git config --global --get crew64.bot.name)" = "B" ] && ok "installer removes legacy aidev.bot.* keys" || bad "legacy keys: aidev=$(git config --global --get aidev.bot.name) crew64=$(git config --global --get crew64.bot.name)"

# 2a2. a legacy [aidev "bot"] section sitting right above the marked block must not take the begin
# marker with it when it is removed (git deletes a section's trailing comment lines too).
printf '[aidev "bot"]\n\tname = Legacy\n\ttokenCommand = echo legacy\n\n' > "$TMP/legacy-section"
python3 -I - "$GIT_CONFIG_GLOBAL" "$TMP/legacy-section" <<'PY'
import pathlib, sys
gc, sec = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text()
text = gc.read_text()
marker = "# >>> orca-bot identity (tools/bot/install-bot-identity.sh) >>>"
assert marker in text
gc.write_text(text.replace(marker, sec + marker, 1))
PY
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c '^# >>> orca-bot identity' "$GIT_CONFIG_GLOBAL")" = 1 ] && [ "$(grep -c '^# <<< orca-bot identity' "$GIT_CONFIG_GLOBAL")" = 1 ] && [ -z "$(git config --global --get aidev.bot.name)" ] && ok "legacy section above the block is removed without losing the begin marker" || bad "legacy-above-block: rc=$rc begin=$(grep -c '^# >>> orca-bot' "$GIT_CONFIG_GLOBAL") end=$(grep -c '^# <<< orca-bot' "$GIT_CONFIG_GLOBAL") aidev=$(git config --global --get aidev.bot.name)"

# 2a3. Codex PR 17: with a malformed marker AND legacy keys, nothing may change, including the legacy keys.
cp "$GIT_CONFIG_GLOBAL" "$TMP/gc.before-malformed"
git config --global aidev.bot.name Legacy2
printf '# >>> orca-bot identity (tools/bot/install-bot-identity.sh) >>>\n[includeIf "gitdir:~/zzz/*/.git/worktrees/"]\n\tpath = orca-bot.gitconfig\n' >> "$GIT_CONFIG_GLOBAL"   # second begin, no end
cp "$GIT_CONFIG_GLOBAL" "$TMP/gc.malformed"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1; rc=$?
[ "$rc" != 0 ] && cmp -s "$GIT_CONFIG_GLOBAL" "$TMP/gc.malformed" && [ "$(git config --global --get aidev.bot.name)" = "Legacy2" ] && ok "malformed marker with legacy keys: non-zero exit and the config, legacy keys included, is byte-identical" || bad "malformed+legacy: rc=$rc identical=$(cmp -s "$GIT_CONFIG_GLOBAL" "$TMP/gc.malformed" && echo yes || echo no) aidev=$(git config --global --get aidev.bot.name)"
cp "$TMP/gc.before-malformed" "$GIT_CONFIG_GLOBAL"   # restore a valid config for the tests below

# 2b. the include rules follow the projects directories that exist, not a hard-coded ~/Projects
GC="$XDG_CONFIG_HOME/git/config"
rules() { grep -c '^\[includeIf "gitdir:' "$GC"; }
# no projects dir at all in this HOME → only the orca workspaces rule
[ "$(rules)" = 1 ] && grep -qF 'gitdir:~/orca/workspaces/' "$GC" && ! grep -qF 'Projects' "$GC" && ok "no projects dir → only the orca/workspaces rule, no ~/Projects" || bad "rules without projects dir: $(grep includeIf "$GC" | tr '\n' ' ')"
# lowercase ~/projects exists → rule for it; re-run replaces the block (no duplicates)
mkdir -p "$HOME/projects"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1
[ "$(rules)" = 2 ] && grep -qF 'gitdir:~/projects/*/.git/worktrees/' "$GC" && [ "$(grep -c '^# >>> orca-bot identity' "$GC")" = 1 ] && ok "~/projects detected → its rule added, block replaced not duplicated" || bad "rules with ~/projects: $(grep -E 'includeIf|identity' "$GC" | tr '\n' ' ')"
# both spellings exist → both rules
mkdir -p "$HOME/Projects"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1
[ "$(rules)" = 3 ] && grep -qF 'gitdir:~/Projects/*/.git/worktrees/' "$GC" && ok "both ~/projects and ~/Projects → both rules" || bad "rules with both: $(grep includeIf "$GC" | tr '\n' ' ')"
# explicit --projects-dir replaces detection
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/code" >/dev/null 2>&1
[ "$(rules)" = 2 ] && grep -qF 'gitdir:~/code/*/.git/worktrees/' "$GC" && ! grep -qF 'gitdir:~/projects/' "$GC" && ok "--projects-dir replaces detection" || bad "rules with --projects-dir: $(grep includeIf "$GC" | tr '\n' ' ')"
# a linked worktree under the configured dir gets the bot identity
mkdir -p "$HOME/code"; git init -q "$HOME/code/r" && git -C "$HOME/code/r" -c user.name=t -c user.email=t@x commit -q --allow-empty -m i && git -C "$HOME/code/r" worktree add -q "$HOME/code/r-wt" -b wt
[ "$(git -C "$HOME/code/r-wt" config user.name)" = "B" ] && [ "$(git -C "$HOME/code/r" config user.name)" != "B" ] && ok "worktree under --projects-dir commits as the bot, main checkout does not" || bad "identity: wt=$(git -C "$HOME/code/r-wt" config user.name) main=$(git -C "$HOME/code/r" config user.name)"
# Codex review of PR 15: an unrelated include right after the managed block must survive a re-run intact,
# a comment inside the block must not orphan a path line, and a directory with config- or glob-special
# characters is refused before the config is touched.
printf '[includeIf "gitdir:~/elsewhere/"]\n\tpath = other.gitconfig\n' >> "$GC"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/code" >/dev/null 2>&1
grep -qF '[includeIf "gitdir:~/elsewhere/"]' "$GC" && grep -qF 'path = other.gitconfig' "$GC" && [ "$(grep -c 'path = other.gitconfig' "$GC")" = 1 ] && ok "unrelated include after the block keeps its header and path" || bad "unrelated include damaged: $(grep -n -E 'includeIf|path =' "$GC" | tr '\n' ' ')"
git config --file "$GC" --get-all includeIf.gitdir:~/elsewhere/.path >/dev/null && ok "config still parses after re-run" || bad "config no longer parses"
before="$(cat "$GC")"
for badd in "$HOME/ba\"d" "$HOME/code[1]" "$HOME/co*de"; do
  "$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$badd" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || bad "special-char dir accepted (rc=$rc): $badd"
done
[ "$before" = "$(cat "$GC")" ] && ok "quote, bracket and star in --projects-dir are refused and the config is untouched" || bad "config changed by a refused --projects-dir"
# Codex cycle 4: symlinks resolve before the pattern is built, because git matches gitdir
# against real paths. A plain alias and an alias followed by .. both map to the real directory.
mkdir -p "$HOME/actual" "$HOME/outer/target" "$HOME/outer/projects2"; ln -sfn "$HOME/actual" "$HOME/alias"; ln -sfn "$HOME/outer/target" "$HOME/link"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/alias" >/dev/null 2>&1
grep -qF 'gitdir:~/actual/*/.git/worktrees/' "$GC" && ! grep -qF 'gitdir:~/alias/' "$GC" && ok "symlinked --projects-dir resolves to the real directory" || bad "alias: $(grep includeIf "$GC" | tr '\n' ' ')"
git init -q "$HOME/actual/r2" && git -C "$HOME/actual/r2" -c user.name=t -c user.email=t@x commit -q --allow-empty -m i && git -C "$HOME/actual/r2" worktree add -q "$HOME/actual/r2-wt" -b wt
[ "$(git -C "$HOME/alias/r2-wt" config user.name)" = "B" ] && ok "worktree reached through the alias commits as the bot" || bad "alias worktree identity: $(git -C "$HOME/alias/r2-wt" config user.name)"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/link/../projects2" >/dev/null 2>&1
grep -qF 'gitdir:~/outer/projects2/*/.git/worktrees/' "$GC" && ! grep -qF 'gitdir:~/projects2/' "$GC" && ok "symlink followed by .. resolves through the link target" || bad "link/..: $(grep includeIf "$GC" | tr '\n' ' ')"
# Codex cycle 5: a clean alias whose TARGET ends in a newline (or a symlink loop) must be refused
# after resolution, which means validating inside Python before the path crosses back into Bash.
mkdir -p "$HOME/outer/bad"$'\n'; ln -sfn "$HOME/outer/bad"$'\n' "$HOME/cleanalias"; ln -sfn "$HOME/loop1" "$HOME/loop2"; ln -sfn "$HOME/loop2" "$HOME/loop1"
before="$(cat "$GC")"; k0="$(git config --global --get crew64.bot.tokenCommand)"
mkdir -p "$HOME/future"   # Codex cycle 6: a loop in an ANCESTOR component must be refused too, with or without a .. after it
for badd in "$HOME/cleanalias" "$HOME/loop1" "$HOME/loop1/child" "$HOME/loop1/../future"; do
  "$BOT/install-bot-identity.sh" --name Q --email q@x --token-command "echo tok-Q" --projects-dir "$badd" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || bad "resolved-path problem accepted (rc=$rc): $badd"
done
[ "$before" = "$(cat "$GC")" ] && [ "$(git config --global --get crew64.bot.tokenCommand)" = "$k0" ] && ok "alias to a newline-named target and a symlink loop are refused after resolution, nothing written" || bad "config or keys changed by a refused resolved path"
# Codex cycle 7: the older-Python fallback resolver must behave the same. CREW64_FORCE_REALPATH_FALLBACK=1 selects it.
ln -sfn "$HOME/loop1/child" "$HOME/alias2"   # Codex cycle 8: an alias whose TARGET has a loop in an ancestor
for badd in "$HOME/loop1/child" "$HOME/loop1/../future" "$HOME/alias2" "$HOME/alias2/deeper"; do
  CREW64_FORCE_REALPATH_FALLBACK=1 "$BOT/install-bot-identity.sh" --name Q --email q@x --token-command "echo tok-Q" --projects-dir "$badd" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] || bad "fallback resolver accepted a loop (rc=$rc): $badd"
done
[ "$before" = "$(cat "$GC")" ] && ok "fallback resolver refuses ancestor loops, nothing written" || bad "fallback resolver changed the config"
CREW64_FORCE_REALPATH_FALLBACK=1 "$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/link/../projects2" >/dev/null 2>&1
grep -qF 'gitdir:~/outer/projects2/*/.git/worktrees/' "$GC" && ! grep -qF 'gitdir:~/projects2/' "$GC" && ok "fallback resolver follows the link before collapsing .." || bad "fallback link/..: $(grep includeIf "$GC" | tr '\n' ' ')"
# Codex cycle 3: a trailing newline survives Bash's \$(...) stripping only if validated on the raw argument.
k0="$(git config --global --get crew64.bot.tokenCommand)"; before="$(cat "$GC")"
"$BOT/install-bot-identity.sh" --name Q --email q@x --token-command "echo tok-Q" --projects-dir "$HOME/code"$'\n' >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ "$before" = "$(cat "$GC")" ] && [ "$(git config --global --get crew64.bot.tokenCommand)" = "$k0" ] && ok "trailing newline in --projects-dir is refused before any write" || bad "trailing LF: rc=$rc config_changed=$([ "$before" = "$(cat "$GC")" ] || echo yes) key=$(git config --global --get crew64.bot.tokenCommand)"
# Codex cycle 2: an unmatched begin marker must abort before any write; relative and
# slash-heavy directories normalise to one absolute pattern; a legacy block followed by
# a user include migrates with the user include intact.
cp "$GC" "$TMP/gc.good"
printf '# >>> orca-bot identity (tools/bot/install-bot-identity.sh) >>>\n[includeIf "gitdir:~/x/*/.git/worktrees/"]\n\tpath = orca-bot.gitconfig\n[includeIf "gitdir:~/elsewhere2/"]\n\tpath = other2.gitconfig\n[review]\n\tkeep = yes\n' > "$GC"
cp "$GC" "$TMP/gc.unmatched"; k1="$(git config --global --get crew64.bot.tokenCommand)"
"$BOT/install-bot-identity.sh" --name Z --email z@x --token-command "echo tok-Z" --projects-dir "$HOME/code" >/dev/null 2>&1; rc=$?
cmp -s "$GC" "$TMP/gc.unmatched" && [ "$rc" != 0 ] && [ "$(git config --global --get crew64.bot.tokenCommand)" = "$k1" ] && ok "unmatched begin marker → non-zero exit, config and keys untouched" || bad "unmatched marker: rc=$rc changed=$(cmp -s "$GC" "$TMP/gc.unmatched" || echo yes)"
cp "$TMP/gc.good" "$GC"
( cd "$HOME" && "$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir code >/dev/null 2>&1 )
grep -qF 'gitdir:~/code/*/.git/worktrees/' "$GC" && ! grep -qF 'gitdir:code/' "$GC" && ok "relative --projects-dir resolves to an absolute pattern" || bad "relative dir: $(grep includeIf "$GC" | tr '\n' ' ')"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/code///" >/dev/null 2>&1
[ "$(grep -c 'gitdir:~/code/\*/.git/worktrees/' "$GC")" = 1 ] && ! grep -qF 'code///' "$GC" && [ "$(git -C "$HOME/code/r-wt" config user.name)" = "B" ] && ok "repeated trailing slashes normalise and the worktree still gets the bot" || bad "trailing slashes: $(grep includeIf "$GC" | tr '\n' ' ')"
printf '[user]\n\tname = Owner\n\temail = owner@x\n\n# orca-bot identity (tools/bot/install-bot-identity.sh)\n[includeIf "gitdir:~/Projects/*/.git/worktrees/"]\n\tpath = orca-bot.gitconfig\n[includeIf "gitdir:~/orca/workspaces/"]\n\tpath = orca-bot.gitconfig\n[includeIf "gitdir:~/elsewhere/"]\n\tpath = other.gitconfig\n' > "$GC"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$HOME/code" >/dev/null 2>&1
! grep -qF 'gitdir:~/Projects/' "$GC" && grep -qF 'gitdir:~/elsewhere/' "$GC" && grep -qF 'path = other.gitconfig' "$GC" && [ "$(grep -c '^# >>> orca-bot' "$GC")" = 1 ] && [ "$(grep -c '^# orca-bot identity (tools' "$GC")" = 0 ] && git config --file "$GC" --list >/dev/null && ok "legacy block migrates to markers; the user include after it survives" || bad "legacy migration: $(grep -n -E 'includeIf|identity|path' "$GC" | tr '\n' ' ')"
git config --global --add crew64.trustedRoot "$R"   # the legacy-migration fixture replaced the global config; re-register the repo
rmdir "$HOME/Projects"; "$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1   # restore detection for the tests below

# 2c. Pushes from agent worktrees go over HTTPS (the bot's credential helper) even when origin
# is an SSH URL; fetches stay on SSH and main checkouts keep their push URL. No network: only
# URL resolution is checked. The includeIf rule matches here because the temporary HOME is a
# real directory and the projects directory sits inside it.
n=0; PD="$HOME/pushproj"; OBC="$XDG_CONFIG_HOME/git/orca-bot.gitconfig"; mkdir -p "$PD"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$PD" >/dev/null 2>&1
[ "$(git config --file "$OBC" --get-all url.https://github.com/.pushInsteadOf)" = $'git@github.com:\nssh://git@github.com/' ] && ok "orca-bot.gitconfig rewrites both GitHub SSH spellings for push" || bad "pushInsteadOf after install: $(git config --file "$OBC" --get-all url.https://github.com/.pushInsteadOf | tr '\n' ' ')"
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" --projects-dir "$PD" >/dev/null 2>&1
[ "$(grep -c '^\[url "https://github.com/"\]$' "$OBC")" = 1 ] && [ "$(git config --file "$OBC" --get-all url.https://github.com/.pushInsteadOf | wc -l)" = 2 ] && ok "a second install leaves exactly one url section with two values" || bad "pushInsteadOf after re-install: $(grep -c 'url "https' "$OBC") sections"
printf '# Agent worktree identity. Installed by tools/bot/install-bot-identity.sh.\n[user]\n\tname = B\n\temail = e@x\n[credential "https://github.com"]\n\thelper =\n\thelper = !%s/.local/bin/git-credential-op-bot\n[url "https://github.com/"]\n\tpushInsteadOf = git@github.com:\n\tpushInsteadOf = ssh://git@github.com/\n' "$HOME" > "$TMP/obc.expected"
cmp -s "$OBC" "$TMP/obc.expected" && ok "orca-bot.gitconfig holds the identity, the helper and the url section, nothing else" || bad "orca-bot.gitconfig content: $(diff "$TMP/obc.expected" "$OBC" | tr '\n' ' ')"
for origin in git@github.com:owner/repo.git ssh://git@github.com/owner/repo.git; do
  n=$((n + 1)); main="$PD/r$n"; wt="$PD/r$n-wt"
  git init -q "$main" && git -C "$main" -c user.name=t -c user.email=t@x commit -q --allow-empty -m i && git -C "$main" remote add origin "$origin" && git -C "$main" worktree add -q "$wt" -b wt
  push_wt="$(git -C "$wt" remote get-url --push origin)"; fetch_wt="$(git -C "$wt" remote get-url origin)"; push_main="$(git -C "$main" remote get-url --push origin)"
  [ "$push_wt" = "https://github.com/owner/repo.git" ] && ok "worktree push URL for $origin resolves to HTTPS" || bad "worktree push URL for $origin: $push_wt"
  [ "$fetch_wt" = "$origin" ] && ok "worktree fetch URL for $origin stays SSH" || bad "worktree fetch URL for $origin: $fetch_wt"
  [ "$push_main" = "$origin" ] && ok "main checkout push URL for $origin stays SSH" || bad "main checkout push URL for $origin: $push_main"
done
"$BOT/install-bot-identity.sh" --name B --email e@x --token-command "echo tok-1" >/dev/null 2>&1   # restore detection for the tests below

# 3. keys set, switch on → gh runs with the token
out="$(cd "$R" && "$BOT/gh-bot" x 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$out" = "tok-1" ] && ok "gh-bot passes the token to gh" || bad "gh-bot: rc=$rc out=$out"

# 4. credential helper answers get for github.com
out="$(cd "$R" && printf 'host=github.com\n\n' | "$BOT/git-credential-op-bot" get 2>/dev/null)"
case "$out" in *"username=B"*password=tok-1*) ok "credential helper prints username and token";; *) bad "helper: '$out'";; esac

# 5. switch off → refuse naming the switch
switch false
err="$(cd "$R" && "$BOT/gh-bot" x 2>&1 >/dev/null)"; rc=$?
[ "$rc" = 1 ] && case "$err" in *bot_identity*) true;; *) false;; esac && ok "gh-bot refuses when bot_identity is off" || bad "switch off: rc=$rc err=$err"

# 6. outside any repo → refuse naming the repository
err="$(cd "$TMP" && "$BOT/gh-bot" x 2>&1 >/dev/null)"; rc=$?
[ "$rc" = 1 ] && case "$err" in *repository*) true;; *) false;; esac && ok "gh-bot refuses outside a repository" || bad "outside repo: rc=$rc err=$err"

# 7. no config file at all → the switch defaults to off → refuse
rm -f "$R/.claude/crew64.json"
err="$(cd "$R" && "$BOT/gh-bot" x 2>&1 >/dev/null)"; rc=$?
[ "$rc" = 1 ] && case "$err" in *bot_identity*) true;; *) false;; esac && ok "gh-bot refuses when no config file exists" || bad "no config: rc=$rc err=$err"

# 8. a repo-local crew64.bot.* value is ignored: only the global config is trusted
switch true
git -C "$R" config crew64.bot.tokenCommand 'echo INJECTED'
git -C "$R" config crew64.bot.name 'Mallory'
out="$(cd "$R" && "$BOT/gh-bot" x 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [ "$out" = "tok-1" ] && ok "repo-local tokenCommand is ignored (global wins)" || bad "repo-local override: rc=$rc out=$out"
out="$(cd "$R" && printf 'host=github.com\n\n' | "$BOT/git-credential-op-bot" get 2>/dev/null)"
case "$out" in *"username=B"*password=tok-1*) ok "repo-local name is ignored by the credential helper";; *) bad "helper with repo-local keys: '$out'";; esac

# 9. review-status.sh (decision 0011): the Codex verdict as a commit status on one SHA,
# through a stubbed gh-bot that records its arguments and answers like the API.
# A review's verdict comes only from the last line of the review file (--review-file);
# a positional clean is only for "no review required: <reason>".
RS="$BOT/review-status.sh"; SHA="0123456789abcdef0123456789abcdef01234567"; OTHER="89abcdef0123456789abcdef0123456789abcdef"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s/gh-bot.args"\nfor a in "$@"; do case "$a" in state=*) echo "${a#state=}";; esac; done\n' "$TMP" > "$TMP/gh-bot-stub"; chmod +x "$TMP/gh-bot-stub"
rs() { rm -f "$TMP/gh-bot.args"; out="$(GH_BOT="$TMP/gh-bot-stub" "$RS" "$@" 2>&1)"; rc=$?; }
review() { printf '%b' "$2" > "$TMP/$1"; }   # name, content (printf %b escapes)
refuses() { # label args... : exit 2 and gh-bot never called
  local label="$1"; shift; rs "$@"
  [ "$rc" = 2 ] && [ ! -e "$TMP/gh-bot.args" ] && ok "review-status refuses $label, gh-bot not called" || bad "$label: rc=$rc out=$out called=$([ -e "$TMP/gh-bot.args" ] && echo yes)"
}
refuses_saying() { # label needle args... : as refuses, and the message names needle
  local label="$1" needle="$2"; shift 2; refuses "$label" "$@"
  case "$out" in *"$needle"*) ok "  the refusal says: $needle";; *) bad "$label: message lacks '$needle': $out";; esac
}

review clean.txt "Findings\n- follow-up: tidy the usage text (tools/x.sh:3)\n\nVERDICT: CLEAN $SHA\n"
rs sky64/crew64 "$SHA" --review-file "$TMP/clean.txt" "codex review clean at $SHA"
[ "$rc" = 0 ] && [ "$out" = success ] && ok "review-status --review-file CLEAN → success, prints the API state" || bad "clean file: rc=$rc out=$out"
args="$(cat "$TMP/gh-bot.args" 2>/dev/null)"
[ "$(sed -n 1p "$TMP/gh-bot.args")" = api ] && grep -qx -- "repos/sky64/crew64/statuses/$SHA" "$TMP/gh-bot.args" && grep -qx -- "--method" "$TMP/gh-bot.args" && grep -qx POST "$TMP/gh-bot.args" \
  && grep -qx context=codex-review "$TMP/gh-bot.args" && grep -qx state=success "$TMP/gh-bot.args" && grep -qx "description=codex review clean at $SHA" "$TMP/gh-bot.args" \
  && ok "review-status posts context codex-review to repos/<owner/repo>/statuses/<sha>" || bad "endpoint/fields: $(echo "$args" | tr '\n' ' ')"
review findings.txt "- blocker: wrong exit code (a.sh:9)\nVERDICT: FINDINGS $SHA\n"
rs sky64/crew64 "$SHA" --review-file "$TMP/findings.txt" "1 blocker"
[ "$rc" = 0 ] && [ "$out" = failure ] && grep -qx state=failure "$TMP/gh-bot.args" && ok "review-status --review-file FINDINGS → failure" || bad "findings file: rc=$rc out=$out"
review trailing.txt "review text\nVERDICT: CLEAN $SHA   \n\n  \n\n"
rs sky64/crew64 "$SHA" --review-file "$TMP/trailing.txt" d
[ "$rc" = 0 ] && [ "$out" = success ] && ok "review-status ignores trailing blank lines and trailing spaces" || bad "trailing: rc=$rc out=$out"
review crlf.txt "review text\r\nVERDICT: CLEAN $SHA\r\n"
rs sky64/crew64 "$SHA" --review-file "$TMP/crlf.txt" d
[ "$rc" = 0 ] && [ "$out" = success ] && ok "review-status accepts CRLF line endings" || bad "crlf: rc=$rc out=$out"
review nonl.txt "review text\nVERDICT: FINDINGS $SHA"
rs sky64/crew64 "$SHA" --review-file "$TMP/nonl.txt" d
[ "$rc" = 0 ] && [ "$out" = failure ] && ok "review-status reads a last line without a final newline" || bad "no final newline: rc=$rc out=$out"

review prose.txt "I found no blockers. The change looks good to merge.\n"
refuses_saying "a review with no verdict line" "no verdict line" sky64/crew64 "$SHA" --review-file "$TMP/prose.txt" d
review noblock.txt "Findings: none.\nno blockers\n"
refuses_saying "a 'no blockers' text without the contract line" "no verdict line" sky64/crew64 "$SHA" --review-file "$TMP/noblock.txt" d
review notlast.txt "VERDICT: CLEAN $SHA\n\nOne more note after the verdict.\n"
refuses_saying "a verdict line that is not the last line" "no verdict line" sky64/crew64 "$SHA" --review-file "$TMP/notlast.txt" d
review empty.txt ""
refuses "an empty review file" sky64/crew64 "$SHA" --review-file "$TMP/empty.txt" d
review lower.txt "verdict: clean $SHA\n"
refuses "a lowercase verdict word line" sky64/crew64 "$SHA" --review-file "$TMP/lower.txt" d
review lowerword.txt "VERDICT: clean $SHA\n"
refuses_saying "a lowercase CLEAN" "malformed verdict line" sky64/crew64 "$SHA" --review-file "$TMP/lowerword.txt" d
review uppersha.txt "VERDICT: CLEAN $(printf %s "$SHA" | tr a-f A-F)\n"
refuses_saying "an uppercase SHA in the verdict line" "malformed verdict line" sky64/crew64 "$SHA" --review-file "$TMP/uppersha.txt" d
review shortsha.txt "VERDICT: CLEAN ${SHA:0:7}\n"
refuses_saying "a short SHA in the verdict line" "malformed verdict line" sky64/crew64 "$SHA" --review-file "$TMP/shortsha.txt" d
review extra.txt "VERDICT: CLEAN $SHA (follow-ups listed above)\n"
refuses_saying "text after the SHA" "malformed verdict line" sky64/crew64 "$SHA" --review-file "$TMP/extra.txt" d
review approved.txt "VERDICT: APPROVED $SHA\n"
refuses_saying "an unknown verdict word" "malformed verdict line" sky64/crew64 "$SHA" --review-file "$TMP/approved.txt" d
review mismatch.txt "VERDICT: CLEAN $OTHER\n"
refuses_saying "a SHA mismatch" "SHA mismatch" sky64/crew64 "$SHA" --review-file "$TMP/mismatch.txt" d
case "$out" in *"$OTHER"*"$SHA"*) ok "  the mismatch message names both SHAs";; *) bad "mismatch message: $out";; esac
review mismatchf.txt "VERDICT: FINDINGS $OTHER\n"
refuses "a FINDINGS verdict for another SHA" sky64/crew64 "$SHA" --review-file "$TMP/mismatchf.txt" d

# Bash `read` drops NUL bytes, so each of these read as a clean verdict before the
# NUL check (Codex review of 49b2d7a). Written with printf octal escapes.
has_nul() { [ "$(LC_ALL=C wc -c < "$1")" -ne "$(LC_ALL=C tr -d '\000' < "$1" | LC_ALL=C wc -c)" ]; }
printf 'VERDICT: CL\000EAN %s\n' "$SHA" > "$TMP/nul-word.txt"
printf 'review text\nVERDICT: CLEAN %s\n\000\n' "$SHA" > "$TMP/nul-line.txt"
printf 'VERDICT: CLEAN %s\000%s\n' "${SHA:0:20}" "${SHA:20}" > "$TMP/nul-sha.txt"
for f in nul-word nul-line nul-sha; do has_nul "$TMP/$f.txt" || bad "fixture $f.txt has no NUL byte"; done
refuses_saying "a NUL inside the verdict word (CL<NUL>EAN)" "contains NUL bytes" sky64/crew64 "$SHA" --review-file "$TMP/nul-word.txt" d
refuses_saying "a valid verdict followed by a NUL-only last line" "contains NUL bytes" sky64/crew64 "$SHA" --review-file "$TMP/nul-line.txt" d
refuses_saying "a NUL inside the verdict SHA" "contains NUL bytes" sky64/crew64 "$SHA" --review-file "$TMP/nul-sha.txt" d

# Only space, tab and CR count as blank, in every locale: a last line holding only a
# vertical tab, a form feed, U+3000 or U+2028 is a non-empty line, not a verdict.
# The UTF-8 cases run under a UTF-8 locale, where [:space:] includes U+3000 and
# U+2028 and [0-9a-f] matches letters such as "à" (en_US.UTF-8).
U8=""; AVAIL="$(locale -a 2>/dev/null || true)"   # en_US first: C.UTF-8 ranges are by code point
for l in en_US.utf8 en_US.UTF-8 C.utf8 C.UTF-8; do printf '%s\n' "$AVAIL" | grep -qx "$l" && { U8="$l"; break; }; done
rs_u8() { if [ -n "$U8" ]; then LC_ALL="$U8" refuses "$@"; else ok "skipped (no UTF-8 locale): $1"; fi; }
printf 'VERDICT: CLEAN %s\n\v\n' "$SHA" > "$TMP/vt-line.txt"
refuses_saying "a verdict followed by a vertical-tab-only line" "no verdict line" sky64/crew64 "$SHA" --review-file "$TMP/vt-line.txt" d
printf 'VERDICT: CLEAN %s\n\f\n' "$SHA" > "$TMP/ff-line.txt"
refuses_saying "a verdict followed by a form-feed-only line" "no verdict line" sky64/crew64 "$SHA" --review-file "$TMP/ff-line.txt" d
printf 'VERDICT: CLEAN %s\n\343\200\200\n' "$SHA" > "$TMP/ideo-line.txt"
rs_u8 "a verdict followed by a U+3000-only line (UTF-8 locale)" sky64/crew64 "$SHA" --review-file "$TMP/ideo-line.txt" d
printf 'VERDICT: CLEAN %s\n\342\200\250\n' "$SHA" > "$TMP/lsep-line.txt"
rs_u8 "a verdict followed by a U+2028-only line (UTF-8 locale)" sky64/crew64 "$SHA" --review-file "$TMP/lsep-line.txt" d
ASHA="${SHA:0:38}"$'\303\240'"${SHA:39}"   # 40 characters, one of them U+00E0
printf 'VERDICT: CLEAN %s\n' "$ASHA" > "$TMP/accent-sha.txt"
rs_u8 "a head SHA and verdict SHA with a non-ASCII letter (UTF-8 locale)" sky64/crew64 "$ASHA" --review-file "$TMP/accent-sha.txt" d
refuses_saying "a missing review file" "cannot read the review file" sky64/crew64 "$SHA" --review-file "$TMP/does-not-exist.txt" d
refuses "a directory as the review file" sky64/crew64 "$SHA" --review-file "$TMP" d
review unreadable.txt "VERDICT: CLEAN $SHA\n"; chmod 000 "$TMP/unreadable.txt"
if [ -r "$TMP/unreadable.txt" ]; then ok "unreadable file case skipped (running as root)"; else refuses "an unreadable review file" sky64/crew64 "$SHA" --review-file "$TMP/unreadable.txt" d; fi
chmod 600 "$TMP/unreadable.txt"
refuses "--review-file without a description" sky64/crew64 "$SHA" --review-file "$TMP/clean.txt"
refuses "--review-file with an extra argument" sky64/crew64 "$SHA" --review-file "$TMP/clean.txt" d extra
refuses "--review-file with a description over 140 characters" sky64/crew64 "$SHA" --review-file "$TMP/clean.txt" "$(printf 'x%.0s' $(seq 141))"

# positional form: findings always, clean only for "no review required: "
rs sky64/crew64 "$SHA" findings "2 blockers"
[ "$rc" = 0 ] && [ "$out" = failure ] && grep -qx state=failure "$TMP/gh-bot.args" && ok "review-status positional findings → failure" || bad "findings: rc=$rc out=$out"
rs sky64/crew64 "$SHA" clean "no review required: docs-only native diff"
[ "$rc" = 0 ] && [ "$out" = success ] && grep -qx "description=no review required: docs-only native diff" "$TMP/gh-bot.args" && ok "review-status positional clean with 'no review required: ' → success" || bad "no review: rc=$rc out=$out"
refuses_saying "a positional clean for a review" "--review-file" sky64/crew64 "$SHA" clean "codex review clean at $SHA"
refuses "a positional clean whose prefix is not at the start" sky64/crew64 "$SHA" clean "trivial; no review required: typo"
refuses "a positional clean with the prefix in another case" sky64/crew64 "$SHA" clean "No review required: typo"

# validations shared by both forms
refuses "a short SHA" sky64/crew64 0123456 findings d
refuses "a 39-character SHA" sky64/crew64 "${SHA%?}" findings d
refuses "a 41-character SHA" sky64/crew64 "${SHA}0" findings d
refuses "an uppercase SHA" sky64/crew64 "$(printf %s "$SHA" | tr a-f A-F)" findings d
refuses "a branch name as SHA" sky64/crew64 main findings d
refuses "a SHA with a trailing newline" sky64/crew64 "$SHA"$'\n' findings d
refuses "an unknown verdict" sky64/crew64 "$SHA" approved d
refuses "an empty verdict" sky64/crew64 "$SHA" "" d
refuses "a repo without owner" crew64 "$SHA" findings d
refuses "a repo with a path climb" "sky64/crew64/../x" "$SHA" findings d
refuses "a repo part that is .." "sky64/.." "$SHA" findings d
refuses "an owner that is ." "./crew64" "$SHA" findings d
refuses "an empty description" sky64/crew64 "$SHA" findings ""
refuses "a multi-line description" sky64/crew64 "$SHA" findings $'line one\nline two'
refuses "a description over 140 characters" sky64/crew64 "$SHA" findings "$(printf 'x%.0s' $(seq 141))"
refuses "three arguments" sky64/crew64 "$SHA" findings
refuses "five positional arguments" sky64/crew64 "$SHA" findings d extra
refuses "a bad SHA with a valid review file" sky64/crew64 main --review-file "$TMP/clean.txt" d
printf '#!/usr/bin/env bash\necho "HTTP 422" >&2; exit 1\n' > "$TMP/gh-bot-fail"; chmod +x "$TMP/gh-bot-fail"
out="$(GH_BOT="$TMP/gh-bot-fail" "$RS" sky64/crew64 "$SHA" --review-file "$TMP/clean.txt" d 2>&1)"; rc=$?
[ "$rc" != 0 ] && ok "review-status fails when the API call fails" || bad "api failure: rc=$rc out=$out"

exit $fail
