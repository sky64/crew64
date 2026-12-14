#!/usr/bin/env python3
"""Claude Code PreToolUse hook: the orchestrator does not write in the main checkout.

Policy (docs/05-delegation.md): a Claude session running in the project's
main checkout is the orchestrator. It reads, runs checks, selects
specialists, and routes review. It never edits tracked files or mutates Git.
Implementers run as Orca workers in their own worktrees, where writes
inside the worktree are allowed.

Decision rules:
- Main checkout (git-dir equals git-common-dir): deny file write tools and
  Bash commands that write files or mutate Git.
- Worktree: allow file write tools only when the real path of the target is
  inside the real path of cwd. Bash is not checked.
- From either: the file write tools may target session scratch under /tmp
  or $TMPDIR, and Claude Code memory files under
  <home>/.claude/projects/<dir>/memory/, home from the password database
  (scratch_target, memory_target). Bash is unchanged.
- From either: the file write tools may target a path below an entry of
  guard.allow_paths in the trusted main checkout's config (allowed_target,
  fix 22): owner-approved directories outside any repository, such as
  ~/.agents/auto-skills. Same strictness as the memory rule.
- Main checkout, Bash (decision 0014): five sync forms are allowed when
  guard.sync_commands in the trusted main checkout's config is on (the
  default): git fetch [--prune|-p|--tags|--all|-q|-v] [<configured remote>],
  git pull --ff-only [-q|-v], git branch -d|--delete <branch>...,
  git remote prune [-n] <configured remote>..., git worktree prune [-n] [-v].
  The base decision is made first, exactly as before 0014 (base_bash_reason);
  only a command it denies can be allowed, and only when the raw command
  text passes positive lists (sync_command_ok, SYNC_LEXEME): every word
  literal for Bash (letters, digits, . _ / @ + -), operators && || ; newline
  |, redirects 2>&1 >/dev/null 2>/dev/null, and every segment a plain
  "git <subcommand>" sync form, a read-only git command with no global
  option, or head, tail or grep after a pipe. Repository config must not
  make fetch, pull or remote prune write outside refs/remotes/
  (SyncContext). Everything else about git there is unchanged.
- Malformed hook input (not JSON, not an object, no tool_name) is denied.

Bash parsing: the whole command is tokenized once with shlex in POSIX mode
with shell operator characters as punctuation, so quotes are respected and
";", "&", "|", "(", ")", redirects and newlines become their own tokens. The
token stream is split into simple commands on those operators. Command
substitution, unterminated quotes and unknown operator runs are parse
failures and deny.

Switching off (decision 0005): features.orchestrator_guard in the MAIN
checkout's .claude/crew64.json, or CREW64_FEATURE_ORCHESTRATOR_GUARD=off
in the environment (ORCHESTRATOR_GUARD=off is the older alias). The env
override wins over the file. A missing, unreadable or wrong-version config
means the guard stays on. A worktree's own copy of the file is never read,
and the config root is crew64_config.trusted_root: the main checkout that git
state points at must also be registered as crew64.trustedRoot in the user's
GLOBAL git config (crew64-enable registers it). A worker that repoints its
commondir, plants a repo, or turns its worktree into a standalone repo gets
an unregistered root, so its config is ignored and the guard stays on. A worker that writes to the main checkout's
file through Bash can still do so: that is the documented tripwire limit
(docs/05, Enforcement), not something this hook can close. These overrides are a
convention, not a boundary, and so is the Bash check below. The Bash check
is pattern based and bypassable; it is a tripwire, not a security boundary.

Exit 2 blocks the tool call and sends stderr back to the agent.
"""
import json
import os
import pwd
import re
import shlex
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
try:
    import crew64_config  # tools/crew64_config.py, the single config reader
except Exception:  # a broken or partial plugin install must not crash the guard open
    crew64_config = None

WRITE_TOOLS = {"Edit", "Write", "MultiEdit", "NotebookEdit"}

# The session scratchpad. A write tool may target /tmp or $TMPDIR from any
# checkout (field fixes 2026-11-18): orchestrators write worker briefs there
# and pass them with worker-start --spec-file. Same no-climb rule as the Bash
# redirect check, realpath so a symlink out of /tmp into a repo is denied, never
# inside a repository or its .git (a repository under /tmp stays a repository),
# and never behind a mount nested in the scratch root (bind-mount aliases).
SCRATCH_ROOT = "/tmp"


def _under(path: str, root: str) -> bool:
    real_root = os.path.realpath(root)
    return path == real_root or path.startswith(real_root.rstrip(os.sep) + os.sep)


def _git_admin_dir(path: str) -> bool:
    """A git administration directory, recognised by shape without git
    discovery: a HEAD file beside either objects/ and refs/ (a .git directory,
    a separate or bare git dir) or a commondir file (a linked worktree's admin
    dir, which borrows objects from the main repository; Codex cycle 3)."""
    if not os.path.isfile(os.path.join(path, "HEAD")):
        return False
    if os.path.isfile(os.path.join(path, "commondir")):
        return True
    return (os.path.isdir(os.path.join(path, "objects"))
            and os.path.isdir(os.path.join(path, "refs")))


def inside_repository(path: str) -> bool:
    """True when path (existing or not) is git metadata or lies under a
    directory that holds a .git entry or is itself a git admin dir. Pure
    filesystem walk: no git subprocess, so GIT_DIR, GIT_CEILING_DIRECTORIES
    and the like cannot steer it (Codex review of PR 20, findings 1 and 2).
    Callers pass both the unresolved and the resolved path, so a symlinked
    .git or a separate git dir is caught on one side or the other. Any error
    while looking counts as inside: the allowance fails closed."""
    if ".git" in path.split(os.sep):
        return True
    probe = path
    try:
        while True:
            if os.path.lexists(os.path.join(probe, ".git")) or _git_admin_dir(probe):
                return True
            parent = os.path.dirname(probe)
            if parent == probe:
                return False
            probe = parent
    except OSError:
        return True


_OCTAL_ESCAPE = re.compile(r"\\([0-7]{3})")


def _unescape(raw: str) -> str:
    """Decode mountinfo's \\ooo escapes (space, tab, newline, backslash and
    any other byte the kernel escapes) in one pass, so a decoded backslash is
    never read as the start of another escape."""
    return _OCTAL_ESCAPE.sub(lambda m: chr(int(m.group(1), 8)), raw)


def _parse_mountinfo_line(line: str):
    """(real mount point, root within its filesystem, fstype, super options)
    for one /proc/self/mountinfo line, or None when it has no " - " separator
    or too few fields. Super options are split on "," before each value is
    decoded (Codex review of PR 51, cycle 2: subvol=/@my\\040home)."""
    head, sep, tail = line.partition(" - ")
    fields = head.split(" ")
    if not sep or len(fields) < 5:
        return None
    rest = tail.split(" ") if tail else []
    fstype = _unescape(rest[0]) if rest else ""
    super_opts = tuple(_unescape(o) for o in rest[2].split(",")) if len(rest) > 2 else ()
    return (os.path.realpath(_unescape(fields[4])), _unescape(fields[3]), fstype, super_opts)


def _mount_table():
    """_parse_mountinfo_line for every mount this process sees. None when
    /proc/self/mountinfo cannot be read."""
    try:
        with open("/proc/self/mountinfo", encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return None
    return [row for row in map(_parse_mountinfo_line, lines) if row is not None]


def _mounts():
    """(mount point, root within its filesystem, fstype) for every mount this
    process sees. None when /proc/self/mountinfo cannot be read."""
    table = _mount_table()
    return None if table is None else [(p, r, f) for p, r, f, _ in table]


SCRATCH_FSTYPES = {"tmpfs", "ramfs"}


def scratch_root_ok(real_path: str, root: str, custom_root: bool) -> bool:
    """Mount checks for a scratch target under root (Codex review of PR 20,
    findings 3 and F2). realpath does not see bind mounts, so: (a) no mount
    point other than root itself may sit between root and the target; (b) a
    custom root ($TMPDIR) must live on a tmpfs or ramfs mount whose root is
    "/", because a bind mount of a repository directory shows the source
    filesystem's type and a non-root mount root. /tmp itself is trusted as the
    spec's scratch root. Unreadable mountinfo denies."""
    mounts = _mounts()
    if mounts is None:
        return False
    real_root = os.path.realpath(root)
    containing = None
    for point, mount_root, fstype in mounts:
        if point != real_root and _under(point, real_root) and _under(real_path, point):
            return False
        if _under(real_root, point) and (containing is None or len(point) > len(containing[0])):
            containing = (point, mount_root, fstype)
    if custom_root and containing is not None:
        if containing[1] != "/" or containing[2] not in SCRATCH_FSTYPES:
            return False
    return True


def scratch_target(target: str, env=None) -> bool:
    """True when target is a session scratch path: absolute, no '..' segment,
    under /tmp or under $TMPDIR (unresolved and resolved), not inside any
    repository or git admin dir on either path, and clear of the mount checks
    in scratch_root_ok. A TMPDIR inside a repository is ignored."""
    env = os.environ if env is None else env
    if not os.path.isabs(target) or ".." in target.split(os.sep):
        return False
    unresolved = os.path.normpath(target)
    real = os.path.realpath(target)
    root, custom = SCRATCH_ROOT, False
    if not (_under(real, SCRATCH_ROOT) and _under(unresolved, SCRATCH_ROOT)):
        tmpdir = env.get("TMPDIR")
        if not tmpdir or not os.path.isabs(tmpdir):
            return False
        root, custom = os.path.realpath(tmpdir), True
        if not _under(real, root) or inside_repository(root) or inside_repository(os.path.normpath(tmpdir)):
            return False
    if inside_repository(unresolved) or inside_repository(real):
        return False
    return scratch_root_ok(real, root, custom)


# Claude Code memory (field fixes 2026-11-26): <home>/.claude/projects/<one
# project directory>/memory/, files at any depth below memory/. Memory files are
# not repository content, so denying them protected nothing and only kept the
# orchestrator from updating its memory.
MEMORY_PARTS = (".claude", "projects")
MEMORY_DIR = "memory"


def _passwd_home():
    """The home directory of the process's uid from the password database.
    Never $HOME, so the environment cannot steer the allowance."""
    return pwd.getpwuid(os.getuid()).pw_dir


def _memory_shape(path: str, base: str) -> bool:
    """True when path is a file below base/.claude/projects/<dir>/memory/."""
    prefix = base.rstrip(os.sep) + os.sep
    if not path.startswith(prefix):
        return False
    parts = path[len(prefix):].split(os.sep)
    return (len(parts) >= 5
            and tuple(parts[:2]) == MEMORY_PARTS
            and parts[2] not in ("", ".", "..")
            and parts[3] == MEMORY_DIR
            and all(part not in ("", ".", "..") for part in parts[4:]))


def _resolve_existing(path: str):
    """(real path, exists) with errors propagated (Codex review of 25803ea,
    blocker 2). The longest existing prefix is resolved with
    realpath(strict=True), so a symlink loop, a dangling symlink or a file
    used as a directory raises. Only missing trailing components, the ones a
    new file would create, are tolerated, and only below a directory. Works
    on Python 3.13: no reliance on os.path.ALLOW_MISSING."""
    head, tail = path, []
    while True:
        try:
            os.lstat(head)  # ELOOP, ENOTDIR, EACCES and the like propagate
            break
        except FileNotFoundError:
            parent = os.path.dirname(head)
            if parent == head:
                raise
            tail.append(os.path.basename(head))
            head = parent
    real = os.path.realpath(head, strict=True)
    if tail and not os.path.isdir(real):
        raise NotADirectoryError(real)
    return os.path.join(real, *reversed(tail)), not tail


def memory_target(target, home=None) -> bool:
    """True when target is a Claude Code memory file: absolute, no '..'
    segment, both the unresolved and the real path below
    <home>/.claude/projects/<one dir>/memory/, and neither path inside a
    repository or git admin dir; existing components resolve strictly and an
    existing target must have one link. home defaults to the password database entry
    for this uid; the parameter exists for the unit test, and the hook never
    sets it. Any error while checking denies."""
    try:
        if not isinstance(target, str) or not os.path.isabs(target):
            return False
        if ".." in target.split(os.sep):
            return False
        home = _passwd_home() if home is None else home
        if not isinstance(home, str) or not os.path.isabs(home):
            return False
        # Only a target already in normal form: normalizing a trailing
        # separator, a doubled separator or a "." segment away could hide an
        # existing file used as a directory from the strict resolver
        # (re-review of 05ec4c0).
        if target != os.path.normpath(target):
            return False
        unresolved = target
        real, exists = _resolve_existing(unresolved)
        real_home = os.path.realpath(home, strict=True)
        if not (_memory_shape(unresolved, os.path.normpath(home))
                or _memory_shape(unresolved, real_home)):
            return False
        if not _memory_shape(real, real_home):
            return False
        # A second name for the inode could be a repository file (Codex review
        # of 25803ea, blocker 1). Any stat error raises and denies.
        if exists and os.stat(real).st_nlink > 1:
            return False
        return not (inside_repository(unresolved) or inside_repository(real))
    except Exception:
        return False

GIT_DENY = {
    "commit", "add", "apply", "am", "cherry-pick", "merge", "rebase", "reset",
    "checkout", "switch", "restore", "rm", "mv", "push", "clean",
    "filter-branch", "fetch", "pull", "notes", "replace", "update-ref",
    "symbolic-ref",
}
# Read-only subcommands allowed with any arguments. Everything not listed
# here, in GIT_DENY, or in the per-subcommand tables below is denied.
GIT_ALLOW = {
    "merge-base", "rev-list", "rev-parse", "ls-files", "ls-tree", "ls-remote",
    "blame", "describe", "name-rev", "cat-file", "for-each-ref", "shortlog",
    "reflog", "check-ignore", "status", "log", "show", "diff", "grep",
    "count-objects", "var", "help", "version",
}
# Global git options that consume the next token as their value.
GIT_GLOBAL_WITH_VALUE = {"-C", "-c", "--git-dir", "--work-tree", "--namespace"}
# Subcommands whose positional arguments mutate unless a listing flag is
# present. Every option must be in the set.
GIT_LISTING_FLAGS = {
    "tag": {"-l", "--list", "-n", "--contains", "--points-at"},
    "branch": {"-l", "-a", "-r", "--list", "--show-current", "--contains",
               "-v", "-vv", "--verbose"},
}
# Subcommands driven by a verb (first positional argument). Only the listed
# verbs and options are read-only; later positionals are operands.
GIT_READ_VERBS = {
    "remote": ({"show", "get-url"}, {"-v", "--verbose", "-n", "--all",
                                     "--push"}, True),
    "stash": ({"list", "show"}, {"-p", "--patch", "--stat"}, False),
    "worktree": ({"list"}, {"--porcelain", "-v", "--verbose"}, False),
    "submodule": ({"status"}, {"--recursive", "--cached"}, False),
}
GIT_CONFIG_READ = {
    "--get", "--get-all", "--get-regexp", "--list", "-l", "--show-origin",
    "--show-scope", "--get-color", "--get-colorbool",
}
GIT_CONFIG_READ_VERBS = {"get", "list"}
GIT_CONFIG_OTHER_FLAGS = {
    "--global", "--local", "--system", "--worktree", "--file", "-f", "--blob",
    "--type", "--bool", "--int", "--bool-or-int", "--path", "--expiry-date",
    "--default", "--null", "-z", "--name-only", "--includes", "--no-includes",
    "--all", "--regexp", "--value", "--fixed-value", "--url",
}

WRITE_COMMANDS = {
    "tee", "cp", "mv", "rm", "touch", "ln", "truncate", "dd", "patch",
    "install", "chmod", "chown",
}
PACKAGE_MANAGERS = {"npm", "pnpm", "yarn", "cargo", "pip", "uv"}
PACKAGE_WRITE_VERBS = {"install", "add", "remove", "uninstall", "update"}
COMMAND_WRAPPERS = {"sudo", "env", "command", "nice", "time"}
IN_PLACE_FLAG = re.compile(r"^(-[a-zA-Z]*i|--in-place)")

PYTHON_WRITE_PATTERNS = [
    r"open\([^)]*['\"][wax]\+?\\?['\"]",
    r"\.write_(text|bytes)\(",
    r"shutil\.(copy\w*|move)\(",
    r"os\.(remove|rename|unlink|replace)\(",
]
# Shell operator characters. shlex returns runs of these as their own
# tokens, with quoted text left intact as ordinary word tokens.
OPERATOR_CHARS = ";&|()<>\n"
COMMAND_SEPARATORS = {";", ";;", "&", "&&", "|", "||", "|&", "(", ")", "((",
                      "))"}
OUTPUT_REDIRECTS = {">", ">>", "&>", "&>>", ">|"}
INPUT_REDIRECTS = {"<", "<<", "<<<", "<&", "<>"}
FD_DUP = {">&"}
# A /tmp or $TMPDIR target may not contain ".." (that could climb back out).
SAFE_REDIRECT_TARGET = re.compile(
    r"^(/dev/null|/tmp/(?!.*\.\.).*|\$\{?TMPDIR\}?(?!.*\.\.).*)$"
)


class ShellParseError(ValueError):
    """Command could not be parsed safely; the caller denies."""


def tokenize(cmd: str):
    """Return the shell token stream with quotes resolved.

    Raises ShellParseError on unterminated quotes and on command
    substitution: any token containing $( or a backtick, quoted or not.
    """
    lex = shlex.shlex(cmd, posix=True, punctuation_chars=OPERATOR_CHARS)
    lex.whitespace = " \t\r"
    lex.whitespace_split = True
    lex.commenters = ""
    try:
        tokens = list(lex)
    except ValueError as exc:
        raise ShellParseError(f"shell parse error: {exc}") from exc
    for i, tok in enumerate(tokens):
        if "`" in tok or "$(" in tok:
            raise ShellParseError("command substitution")
        if tok == "$" and i + 1 < len(tokens) and tokens[i + 1] == "(":
            raise ShellParseError("command substitution")
    return tokens


def is_operator(tok: str) -> bool:
    return bool(tok) and all(c in OPERATOR_CHARS for c in tok)


def split_commands(tokens):
    """Split the token stream into (argv_lists, output_redirect_targets).

    A fd number before a redirect (the 2 in 2>&1) and the operands of input
    redirects and fd duplication are dropped from argv. Unknown operator runs
    and a trailing redirect without a target raise ShellParseError.
    """
    commands, targets, current = [], [], []
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        i += 1
        if not is_operator(tok):
            current.append(tok)
            continue
        op = tok.replace("\n", "")
        if op == "" or op in COMMAND_SEPARATORS:
            if current:
                commands.append(current)
            current = []
            continue
        if current and current[-1].isdigit():
            current.pop()
        if i >= len(tokens) or is_operator(tokens[i]):
            raise ShellParseError(f"redirect {tok!r} without an operand")
        if op in OUTPUT_REDIRECTS:
            targets.append(tokens[i])
        elif op not in INPUT_REDIRECTS and op not in FD_DUP:
            raise ShellParseError(f"unknown shell operator {tok!r}")
        i += 1
    if current:
        commands.append(current)
    return commands, targets


ORCA_COMMANDS = {"orca", "orca-ide"}


def is_single_orca_cli(tokens) -> bool:
    """Exempt only one plain orca invocation with no shell operators."""
    return bool(tokens) and tokens[0] in ORCA_COMMANDS and not any(
        is_operator(t) for t in tokens
    )


def strip_wrappers(argv):
    i = 0
    while i < len(argv) and (argv[i] in COMMAND_WRAPPERS or re.match(r"^\w+=", argv[i])):
        i += 1
    return argv[i:]


def git_subcommand(argv):
    """Return (subcommand, args) after git's global options."""
    i = 1
    while i < len(argv):
        tok = argv[i]
        if tok in GIT_GLOBAL_WITH_VALUE:
            i += 2
        elif tok.startswith("-"):
            i += 1
        else:
            return tok, argv[i + 1:]
    return None, []


def option_name(arg: str) -> str:
    return arg.split("=", 1)[0]


def git_listing_reason(sub, args):
    flags = {option_name(a) for a in args if a.startswith("-")}
    positional = [a for a in args if not a.startswith("-")]
    if not flags <= GIT_LISTING_FLAGS[sub]:
        return f"git {sub} with a non-listing option"
    if positional and not flags:
        return f"git {sub} with a positional argument and no listing flag"
    return None


def git_verb_reason(sub, args):
    verbs, allowed_flags, bare_ok = GIT_READ_VERBS[sub]
    flags = {option_name(a) for a in args if a.startswith("-")}
    positional = [a for a in args if not a.startswith("-")]
    if not flags <= allowed_flags:
        return f"git {sub} with a mutating or unknown option"
    if not positional:
        return None if bare_ok else f"git {sub} without a read-only verb"
    if positional[0] not in verbs:
        return f"git {sub} {positional[0]} is not read-only"
    return None


def git_config_reason(args):
    flags = {option_name(a) for a in args if a.startswith("-")}
    positional = [a for a in args if not a.startswith("-")]
    if not flags <= (GIT_CONFIG_READ | GIT_CONFIG_OTHER_FLAGS):
        return "git config with a write or unknown option"
    read_verb = bool(positional) and positional[0] in GIT_CONFIG_READ_VERBS
    if flags & GIT_CONFIG_READ or read_verb:
        return None
    return "git config write"


# Decision 0014: the sync forms. Each subcommand lists its allowed options,
# matched as whole tokens, so "--prune=x", "-pq" and "--" are unknown and deny.
SYNC_FETCH_FLAGS = {"--prune", "-p", "--tags", "--all", "--quiet", "-q",
                    "--verbose", "-v"}
SYNC_PULL_FLAGS = {"--ff-only", "--quiet", "-q", "--verbose", "-v"}
SYNC_BRANCH_DELETE = {"-d", "--delete"}
SYNC_REMOTE_PRUNE_FLAGS = {"-n", "--dry-run"}
SYNC_WORKTREE_PRUNE_FLAGS = {"-n", "--dry-run", "-v", "--verbose"}
SYNC_SUBCOMMANDS = {"fetch", "pull", "branch", "remote", "worktree"}
# Correction cycle 1 (Codex review of c4c60e4). The allowance reads the raw
# command text, never shlex tokens, because Bash expands and interprets the
# text after the hook has decided. A command earns the allowance only when the
# whole text is one of these lexemes, in order:
# - a word of SYNC_WORD_CHARS only. Nothing in the set is special to Bash: no
#   $ (expansion, $'...'), backtick, backslash or quote, no * ? [ ] (globs),
#   { } (braces), ~ (tilde), ! (history), # (comment), = (assignment), ( ) or
#   < > outside the redirects below. A word is then exactly the argv entry
#   Bash passes, so a branch whose name needs other characters is simply not
#   deletable through the allowance;
# - spaces and tabs;
# - an operator from SYNC_OPERATORS: && || ; newline |. No &, no |&, no
#   parentheses, so no background job, subshell, group or function definition;
# - a redirect from SYNC_REDIRECTS, followed by a blank, an operator or the
#   end. No input redirect, here-document, here-string or file target.
# Every segment between operators must then be one of: a sync form (plain
# "git <subcommand>", see sync_form_ok); a read-only git command with the
# subcommand right after "git" (git_reason is None, no global option); or, only
# after a "|", an output filter from SYNC_FILTERS. head, tail and grep are
# external programs, not builtins: they read their input and write standard
# output, and cannot set a variable, define a function, change directory or
# write a file, so nothing they do changes what a later git resolves to. Every
# builtin or keyword that can assign or define (printf -v, read, mapfile,
# declare, let, getopts, eval, source, ., cd, export, coproc, function and the
# rest) is outside the list because the list is positive.
SYNC_WORD_CHARS = "A-Za-z0-9._/@+-"
SYNC_OPERATORS = ("&&", "||", ";", "\n", "|")
SYNC_REDIRECTS = ("2>&1", ">/dev/null", "2>/dev/null")
SYNC_FILTERS = {"head", "tail", "grep"}
_SYNC_END = r"(?=[ \t\n;&|]|\Z)"
SYNC_LEXEME = re.compile(
    r"(?P<blank>[ \t]+)"
    r"|(?P<op>&&|\|\||;|\n|\|)"
    r"|(?P<redirect>2>&1|2>/dev/null|>/dev/null)" + _SYNC_END
    + r"|(?P<word>[" + SYNC_WORD_CHARS + r"]+)" + _SYNC_END
)
# Where fetch, pull and remote prune write is decided by repository config as
# well as argv (Codex review of PR 52; b080cf3 dropped the 0.12.0 fetch
# allowance for this). Keys as git config --get-regexp prints them: section
# and variable lower-cased.
SYNC_CONFIG_KEYS = r"^(remote\..*\.(fetch|mirror|prunetags)|fetch\.prunetags)$"
FALSE_VALUES = ("false", "no", "off", "0")
# Legacy remote definitions, whose Pull: lines are refspecs.
LEGACY_REMOTE_DIRS = ("remotes", "branches")
SYNC_REMOTE_FORMS = {"fetch", "pull", "remote"}


class SyncContext:
    """What the sync check needs: whether the allowance is on, and the main
    checkout whose remotes a remote name must match (listed lazily, once)."""

    def __init__(self, enabled: bool, cwd: str):
        self.enabled = enabled
        self.cwd = cwd
        self._remotes = None

    def remotes(self) -> set:
        """Configured remote names of cwd; empty when git cannot list them."""
        if self._remotes is None:
            try:
                out = subprocess.run(
                    ["git", "-C", self.cwd, "remote"],
                    capture_output=True, text=True, timeout=5, check=True,
                ).stdout
                self._remotes = {line.strip() for line in out.splitlines() if line.strip()}
            except Exception:
                self._remotes = set()
        return self._remotes

    def _git(self, *args):
        return subprocess.run(["git", "-C", self.cwd, *args],
                              capture_output=True, text=True, timeout=5)

    def remote_config_ok(self) -> bool:
        """True when no configured refspec writes outside refs/remotes/, no
        remote is a mirror, pruneTags is not set, and no legacy remote file
        exists. Any failure to read reports False."""
        try:
            out = self._git("config", "--get-regexp", SYNC_CONFIG_KEYS)
            if out.returncode not in (0, 1) or (out.returncode == 1 and out.stdout.strip()):
                return False
            for line in out.stdout.splitlines():
                key, _, value = line.partition(" ")
                if not _sync_config_entry_ok(key, value.strip()):
                    return False
            common = self._git("rev-parse", "--path-format=absolute", "--git-common-dir")
            if common.returncode != 0 or not common.stdout.strip():
                return False
            for name in LEGACY_REMOTE_DIRS:
                legacy = os.path.join(common.stdout.strip(), name)
                if os.path.lexists(legacy) and (not os.path.isdir(legacy) or os.listdir(legacy)):
                    return False
            return True
        except Exception:
            return False

    def upstream_ok(self) -> bool:
        """True when the current branch's upstream remote is a configured
        remote name, so pull --ff-only cannot fast-forward to a local branch
        (branch.<name>.remote=.) or a URL."""
        try:
            head = self._git("symbolic-ref", "--short", "-q", "HEAD")
            branch = head.stdout.strip()
            if head.returncode != 0 or not branch:
                return False
            remote = self._git("config", "--get", f"branch.{branch}.remote")
            return remote.returncode == 0 and remote.stdout.strip() in self.remotes()
        except Exception:
            return False


def _sync_config_entry_ok(key: str, value: str) -> bool:
    if key.endswith(".mirror") or key.endswith(".prunetags"):
        return value.lower() in FALSE_VALUES
    spec = value[1:] if value.startswith("+") else value
    if spec.startswith("^") or ":" not in spec:
        return True  # a negative or source-only refspec writes nothing
    return spec.split(":", 1)[1].startswith("refs/remotes/")


def _split_args(args):
    flags = [a for a in args if a.startswith("-")]
    return flags, [a for a in args if not a.startswith("-")]


def sync_form_ok(args_after_git, ctx: SyncContext) -> bool:
    """True when the tokens after a plain "git" are one of the five sync forms."""
    if not args_after_git:
        return False
    sub, args = args_after_git[0], args_after_git[1:]
    flags, positional = _split_args(args)
    if sub == "fetch":
        return (set(flags) <= SYNC_FETCH_FLAGS and len(positional) <= 1
                and all(p in ctx.remotes() for p in positional))
    if sub == "pull":
        return set(flags) <= SYNC_PULL_FLAGS and "--ff-only" in flags and not positional
    if sub == "branch":
        return (bool(flags) and set(flags) <= SYNC_BRANCH_DELETE
                and bool(positional))
    if sub == "remote":
        if not args or args[0] != "prune":
            return False
        flags, positional = _split_args(args[1:])
        return (set(flags) <= SYNC_REMOTE_PRUNE_FLAGS and bool(positional)
                and all(p in ctx.remotes() for p in positional))
    if sub == "worktree":
        if not args or args[0] != "prune":
            return False
        flags, positional = _split_args(args[1:])
        return set(flags) <= SYNC_WORKTREE_PRUNE_FLAGS and not positional
    return False


def is_sync_segment(argv, ctx) -> bool:
    """A plain sync form: argv[0] is exactly "git", the subcommand is the very
    next token (no global options), and nothing was stripped in front."""
    if not (ctx is not None and ctx.enabled and len(argv) >= 2
            and argv[0] == "git" and argv[1] in SYNC_SUBCOMMANDS
            and sync_form_ok(argv[1:], ctx)):
        return False
    if argv[1] in SYNC_REMOTE_FORMS and not ctx.remote_config_ok():
        return False
    return argv[1] != "pull" or ctx.upstream_ok()


def git_reason(argv):
    sub, args = git_subcommand(argv)
    if sub is None or sub in GIT_ALLOW:
        return None
    if sub in GIT_DENY:
        return f"git {sub} mutates the repository"
    if sub in GIT_LISTING_FLAGS:
        return git_listing_reason(sub, args)
    if sub in GIT_READ_VERBS:
        return git_verb_reason(sub, args)
    if sub == "config":
        return git_config_reason(args)
    return f"git {sub} is not in the read-only list"


def literal_segments(cmd: str):
    """[(operator before the segment, words)] when the raw text is made of the
    SYNC_LEXEME lexemes only, else None. Redirects are dropped: each is one of
    SYNC_REDIRECTS. An empty segment is None."""
    text = cmd.strip(" \t\n")
    segments, words, before, pos = [], [], "", 0
    while pos < len(text):
        m = SYNC_LEXEME.match(text, pos)
        if m is None:
            return None
        pos = m.end()
        if m.lastgroup == "word":
            words.append(m.group())
        elif m.lastgroup == "op":
            if not words:
                return None
            segments.append((before, words))
            words, before = [], m.group()
    if not words:
        return None
    segments.append((before, words))
    return segments


def literal_segment_ok(before: str, words) -> bool:
    """One segment of a literal command: a read-only git command with the
    subcommand right after git, or an output filter right after a pipe."""
    if words[0] == "git":
        return len(words) >= 2 and not words[1].startswith("-") and git_reason(words) is None
    return before == "|" and words[0] in SYNC_FILTERS


def sync_command_ok(cmd: str, ctx) -> bool:
    """True when the whole raw command earns the sync allowance: every lexeme,
    operator and redirect on the allow lists above, at least one sync form,
    and every other segment a read-only git command or a filter after |."""
    if ctx is None or not ctx.enabled:
        return False
    segments = literal_segments(cmd)
    if segments is None:
        return False
    found = False
    for before, words in segments:
        if is_sync_segment(words, ctx):
            found = True
        elif not literal_segment_ok(before, words):
            return False
    return found


def segment_reason(argv):
    argv = strip_wrappers(argv)
    if not argv:
        return None
    name = os.path.basename(argv[0])
    rest = argv[1:]
    if name == "git":
        return git_reason(argv)
    if name in WRITE_COMMANDS:
        return f"{name} writes files"
    if name in ("sed", "perl") and any(IN_PLACE_FLAG.match(a) for a in rest):
        return f"{name} edits in place"
    if name in PACKAGE_MANAGERS and rest and rest[0] in PACKAGE_WRITE_VERBS:
        return f"{name} {rest[0]} changes dependencies"
    return None


def bash_reason(cmd: str, ctx=None):
    """The base decision first, exactly as before decision 0014; only a
    command it denies can then be allowed, and only by sync_command_ok."""
    reason = base_bash_reason(cmd)
    if reason is not None and sync_command_ok(cmd, ctx):
        return None
    return reason


def base_bash_reason(cmd: str):
    try:
        tokens = tokenize(cmd)
        if is_single_orca_cli(tokens):
            return None
        commands, targets = split_commands(tokens)
    except ShellParseError as exc:
        return f"cannot parse command safely ({exc})"
    for pat in PYTHON_WRITE_PATTERNS:
        if re.search(pat, cmd):
            return f"matches write pattern: {pat}"
    for argv in commands:
        reason = segment_reason(argv)
        if reason:
            return reason
    for target in targets:
        if not SAFE_REDIRECT_TARGET.match(target):
            return f"redirects output to a file ({target})"
    return None


def in_worktree(cwd: str) -> bool:
    try:
        out = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--git-dir", "--git-common-dir"],
            capture_output=True, text=True, timeout=5, check=True,
        ).stdout.splitlines()
    except Exception:
        return False
    if len(out) != 2:
        return False
    git_dir, common = (os.path.realpath(os.path.join(cwd, p)) for p in out)
    return git_dir != common


def _below(path: str, root: str) -> bool:
    """True when path is strictly below root."""
    return path.startswith(root.rstrip(os.sep) + os.sep)


def _at_or_below(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def allow_mounts_ok(real_target: str, real_root: str, table) -> bool:
    """Mount checks for a guard.allow_paths target (Codex review of PR 51, P1):
    realpath does not see bind mounts, so (a) no mount point may sit at the
    entry or between it and the target, and (b) the mount that holds the
    entry must expose its filesystem from its root ("/"), or be a btrfs
    subvolume mounted at its own subvolume (root equal to its subvol=
    option), never a bind of a subdirectory, whose source path cannot be
    checked for a repository. An unreadable table denies."""
    if table is None:
        return False
    containing = None
    for point, mount_root, fstype, opts in table:
        if _at_or_below(point, real_root) and _at_or_below(real_target, point):
            return False
        if _at_or_below(real_root, point) and (containing is None or len(point) > len(containing[0])):
            containing = (point, mount_root, fstype, opts)
    if containing is None:
        return False
    _, mount_root, fstype, opts = containing
    if mount_root == "/":
        return True
    options = opts.split(",") if isinstance(opts, str) else opts
    return fstype == "btrfs" and f"subvol={mount_root}" in options


def allowed_target(target, roots) -> bool:
    """True when target is a file below one of roots (guard.allow_paths, fix 22):
    absolute, in normal form, no '..' segment; the unresolved path below the
    root as written or resolved, the real path below the resolved root;
    existing components resolve strictly; an existing target has one link;
    neither the root nor the target lies inside a repository; no mount
    aliases (allow_mounts_ok). Any error while checking denies."""
    try:
        if not isinstance(target, str) or not os.path.isabs(target):
            return False
        if ".." in target.split(os.sep) or target != os.path.normpath(target):
            return False
        real, exists = _resolve_existing(target)
        for root in roots:
            if not (isinstance(root, str) and os.path.isabs(root)):
                continue
            real_root = os.path.realpath(root, strict=True)
            if inside_repository(root) or inside_repository(real_root):
                continue
            if not (_below(target, os.path.normpath(root)) or _below(target, real_root)):
                continue
            if not _below(real, real_root):
                continue
            if exists and os.stat(real).st_nlink > 1:
                return False
            if inside_repository(target) or inside_repository(real):
                return False
            return allow_mounts_ok(real, real_root, _mount_table())
        return False
    except Exception:
        return False


def configured_allow_paths(cwd: str) -> list:
    """guard.allow_paths of the trusted main checkout governing cwd; [] when
    the reader is unavailable, the root is untrusted or anything fails."""
    if crew64_config is None:
        return []
    try:
        return crew64_config.allow_paths(crew64_config.load_config(crew64_config.trusted_root(cwd)))
    except Exception:
        return []


def configured_sync_commands(cwd: str) -> bool:
    """guard.sync_commands for the main checkout at cwd (decision 0014). On
    without a trusted root or without a config file, as the shipped default;
    off when the reader is unavailable, the trusted file exists but cannot
    be read or parsed, or anything fails."""
    if crew64_config is None:
        return False
    try:
        root = crew64_config.trusted_root(cwd)
        if root is None:
            return True
        path = crew64_config.config_path(root)
        if not os.path.lexists(path):
            return True
        cfg = crew64_config.load_config(root)
        return cfg is not None and crew64_config.sync_commands(cfg) is True
    except Exception:
        return False


def path_outside_cwd(cwd: str, tool_input: dict):
    """Reason string when the write target is not inside cwd, else None."""
    target = tool_input.get("file_path") or tool_input.get("notebook_path")
    if not isinstance(target, str) or not target:
        return "write tool without a file path"
    real_cwd = os.path.realpath(cwd)
    real_target = os.path.realpath(os.path.join(real_cwd, target))
    if os.path.commonpath([real_cwd, real_target]) != real_cwd:
        return f"target {real_target} is outside the worktree {real_cwd}"
    return None


def deny(reason: str) -> int:
    sys.stderr.write(
        f"orchestrator-guard: denied ({reason}). The orchestrator does not "
        "write or commit. Delegate the change to an implementer in an Orca "
        "worktree (orca worktree create --agent ...), and keep implementer "
        "writes inside that worktree (see docs/05-delegation.md). For a native "
        "task, move into its task worktree first (orchestrator skill, "
        "Process ladder). To sync the main checkout, run git fetch, "
        "git pull --ff-only, git branch -d, git remote prune or git worktree "
        "prune as a plain command (guard.sync_commands, decision 0014).\n"
    )
    return 2


def decide(payload) -> int:
    if not isinstance(payload, dict):
        return deny("invalid hook input: payload is not a JSON object")
    tool = payload.get("tool_name")
    if not isinstance(tool, str) or not tool:
        return deny("invalid hook input: missing tool_name")
    tool_input = payload.get("tool_input")
    if tool_input is None:
        tool_input = {}
    if not isinstance(tool_input, dict):
        return deny("invalid hook input: tool_input is not an object")
    cwd = payload.get("cwd") or os.getcwd()
    if tool not in WRITE_TOOLS and tool != "Bash":
        return 0
    if tool in WRITE_TOOLS:
        target = tool_input.get("file_path") or tool_input.get("notebook_path")
        if isinstance(target, str) and (scratch_target(target) or memory_target(target)):
            return 0
        if isinstance(target, str) and allowed_target(target, configured_allow_paths(cwd)):
            return 0
    if in_worktree(cwd):
        if tool in WRITE_TOOLS:
            reason = path_outside_cwd(cwd, tool_input)
            if reason:
                return deny(reason)
        return 0
    if tool in WRITE_TOOLS:
        return deny("file write tool in the main checkout")
    command = tool_input.get("command")
    if not isinstance(command, str):
        return deny("Bash tool call without a command string")
    reason = bash_reason(command, SyncContext(configured_sync_commands(cwd), cwd))
    if reason is None:
        return 0
    return deny(f"main checkout, {reason}")


def guard_switched_off(payload) -> bool:
    """True when the switch is off by env or by the main checkout's config.

    Any failure to read the config counts as "on": the guard fails closed.
    """
    if crew64_config is None:
        # Reader unavailable: only the legacy human override applies; the file is not read.
        if os.environ.get("ORCHESTRATOR_GUARD", "").lower() == "off":
            sys.stderr.write("orchestrator-guard: off by config (environment)\n")
            return True
        return False
    cwd = payload.get("cwd") if isinstance(payload, dict) else None
    cwd = cwd if isinstance(cwd, str) and cwd else os.getcwd()
    try:
        # trusted_root rejects a root a worker could have planted (see crew64_config).
        root = crew64_config.trusted_root(cwd)
        cfg = crew64_config.load_config(root)
        if crew64_config.feature(cfg, "orchestrator_guard") is False:
            from_env = crew64_config.feature(None, "orchestrator_guard") is False
            source = "environment" if from_env else crew64_config.config_path(root)
            sys.stderr.write(f"orchestrator-guard: off by config ({source})\n")
            return True
    except Exception:  # unreadable config or git: stay on
        return False
    return False


def main() -> int:
    try:
        payload = json.load(sys.stdin)
    except (ValueError, UnicodeDecodeError) as exc:
        return deny(f"invalid hook input: not JSON ({exc})")
    if guard_switched_off(payload):
        return 0
    try:
        return decide(payload)
    except Exception as exc:  # never crash open
        return deny(f"internal error, denying by default: {exc!r}")


if __name__ == "__main__":
    sys.exit(main())
