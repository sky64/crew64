#!/usr/bin/env python3
"""The reader of .claude/crew64.json. Standard library only.

    python3 -I tools/crew64_config.py get <dotted.key>   value, or exit 1
    python3 -I tools/crew64_config.py get this_host      the platform.hosts key for this machine, or none
    python3 -I tools/crew64_config.py check <path>        validate, exit 1 + reasons

The file holds two switches and the machine list:

    features.bot_identity            agents push and merge as the bot (default false)
    features.native_worktree_access  crew64-enable lists the Orca worktree directory
                                     in .claude/settings.local.json (default true)
    platform.hosts                   per machine: hostnames, and the DeepSeek profile names
    platform.worktree_root           where Orca puts worktrees

Keys from older versions (model ladder, limits, guard, gateway, models) are
accepted and ignored.

The config is read from the MAIN checkout (parent of the git common dir),
never from a worktree's branch, and only when that checkout is registered as
crew64.trustedRoot in the user's GLOBAL git config (crew64-enable adds it), so
a worker cannot switch the bot identity on for itself. A missing, unreadable
or wrong-version file counts as absent and the shipped defaults apply.
CREW64_FEATURE_<NAME>=on|off beats the file.
"""
import json
import os
import socket
import subprocess
import sys

CONFIG_REL = os.path.join(".claude", "crew64.json")
VERSION = 1
FEATURES = ("bot_identity", "native_worktree_access")
ENV_PREFIX = "CREW64_FEATURE_"
THIS_HOST_ENV = "CREW64_THIS_HOST"

def _defaults_path() -> str:
    here = os.path.dirname(os.path.abspath(__file__))
    return os.path.join(os.path.dirname(here), "config", "crew64.defaults.json")


def defaults() -> dict:
    with open(_defaults_path(), encoding="utf-8") as fh:
        return json.load(fh)


def _git_paths(cwd: str):
    """(git_dir, common_dir, toplevel) as absolute paths, or None outside a repo."""
    try:
        out = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--path-format=absolute",
             "--git-dir", "--git-common-dir", "--show-toplevel"],
            capture_output=True, text=True, check=False, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0:
        return None
    lines = out.stdout.splitlines()
    if len(lines) < 2 or not lines[0] or not lines[1]:
        return None
    toplevel = lines[2] if len(lines) > 2 and lines[2] else None
    return lines[0], lines[1], toplevel


def _inside_or_equal(path: str, parent: str) -> bool:
    real_path, real_parent = os.path.realpath(path), os.path.realpath(parent)
    return real_path == real_parent or os.path.commonpath([real_path, real_parent]) == real_parent


def main_checkout(cwd: str):
    """Parent of the git common dir for cwd, or None outside a repo. Untrusted:
    a worker can repoint its worktree's commondir. Use trusted_root for config."""
    paths = _git_paths(cwd)
    return os.path.dirname(paths[1]) if paths else None


def candidate_root(cwd: str):
    """The main checkout git state points at for cwd, after structural checks.

    In the main checkout (git dir equals common dir) that is the toplevel.
    In a linked worktree the candidate is the parent of the common dir, and it
    is rejected when it is the worktree itself or anything inside it, or when
    the worktree's admin dir does not live under <common>/worktrees/. This is
    still derived from git state a worker can edit (it can even turn its
    worktree into a standalone repo), so it is a candidate, not a trusted root.
    """
    paths = _git_paths(cwd)
    if not paths:
        return None
    git_dir, common, toplevel = paths
    if os.path.realpath(git_dir) == os.path.realpath(common):
        return toplevel or os.path.dirname(common)
    root = os.path.dirname(common)
    if toplevel and _inside_or_equal(root, toplevel):
        return None
    if os.path.basename(common) != ".git" or not os.path.isdir(common):
        return None
    worktrees_dir = os.path.join(os.path.realpath(common), "worktrees")
    if not _inside_or_equal(git_dir, worktrees_dir) or os.path.realpath(git_dir) == worktrees_dir:
        return None
    return root


def registered_roots():
    """Main checkouts registered as trusted in the user's GLOBAL git config
    (crew64.trustedRoot, multi-valued; crew64-enable adds the entry). The
    global config is the pin outside any file a worker can edit in its
    worktree; a worker that rewrites it through Bash is the tripwire limit."""
    try:
        out = subprocess.run(
            ["git", "config", "--global", "--get-all", "crew64.trustedRoot"],
            capture_output=True, text=True, check=False, timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return []
    if out.returncode != 0:
        return []
    return [os.path.realpath(line.strip()) for line in out.stdout.splitlines() if line.strip()]


def trusted_root(cwd: str):
    """The main checkout whose config may govern cwd, or None.

    The structural candidate (candidate_root) must also be registered in the
    user's global git config. Without the registration the file is reported
    as untrusted by `status` and every reader falls back to the defaults.
    """
    root = candidate_root(cwd)
    if root and os.path.realpath(root) in registered_roots():
        return root
    return None


def config_path(root: str) -> str:
    return os.path.join(root, CONFIG_REL)


def load_config(root):
    """Parsed config for the checkout at root, or None when absent or invalid."""
    if not root:
        return None
    try:
        with open(config_path(root), encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    if not isinstance(data, dict) or data.get("version") != VERSION:
        return None
    return data

def feature(cfg, name: str, env=None):
    """Switch value: env override, then the file, then the shipped default."""
    env = os.environ if env is None else env
    if name not in FEATURES:
        return None
    low = env.get(ENV_PREFIX + name.upper(), "").strip().lower()
    if low in ("on", "true", "1"):
        return True
    if low in ("off", "false", "0"):
        return False
    feats = cfg.get("features") if isinstance(cfg, dict) else None
    if isinstance(feats, dict) and isinstance(feats.get(name), bool):
        return feats[name]
    return defaults()["features"].get(name)


def _short_host(name) -> str:
    return name.strip().split(".")[0].lower() if isinstance(name, str) else ""


def _valid_hostnames(value) -> bool:
    return (isinstance(value, list) and len(value) > 0
            and all(isinstance(n, str) and _short_host(n) for n in value))


def this_host(cfg, env=None, hostname=None):
    """The platform.hosts key for the machine running this reader, or None.

    CREW64_THIS_HOST names the entry outright (and must be a key). Otherwise
    the first entry, in key order, whose `hostnames` list holds this machine's
    short hostname (case and any domain suffix ignored). Entries without a
    valid `hostnames` list never match. An untrusted or absent config uses
    the shipped defaults, which list no hosts.
    """
    env = os.environ if env is None else env
    eff = cfg if isinstance(cfg, dict) else defaults()
    platform = eff.get("platform") if isinstance(eff.get("platform"), dict) else {}
    hosts = platform.get("hosts") if isinstance(platform.get("hosts"), dict) else {}
    forced = env.get(THIS_HOST_ENV, "").strip()
    if forced:
        return forced if forced in hosts else None
    me = _short_host(hostname if hostname is not None else socket.gethostname())
    for key in sorted(hosts):
        entry = hosts[key]
        names = entry.get("hostnames") if isinstance(entry, dict) else None
        if _valid_hostnames(names) and me in {_short_host(n) for n in names}:
            return key
    return None


def check(data) -> list:
    """Problems with a parsed config; empty list means valid."""
    if not isinstance(data, dict):
        return ["config is not a JSON object"]
    problems = []
    if data.get("version") != VERSION:
        problems.append(f"version must be {VERSION}")
    feats = data.get("features", {})
    if not isinstance(feats, dict):
        problems.append("features must be an object")
    else:
        for name in FEATURES:
            if name in feats and not isinstance(feats[name], bool):
                problems.append(f"features.{name} must be true or false")
    platform = data.get("platform", {})
    if not isinstance(platform, dict):
        problems.append("platform must be an object")
        return problems
    hosts = platform.get("hosts", {})
    if not isinstance(hosts, dict):
        problems.append("platform.hosts must be an object")
    else:
        for key, entry in sorted(hosts.items()):
            if not isinstance(entry, dict):
                problems.append(f"platform.hosts.{key} must be an object")
            elif "hostnames" in entry and not _valid_hostnames(entry["hostnames"]):
                problems.append(f"platform.hosts.{key}.hostnames must be a list of host names")
    if "worktree_root" in platform:
        root = platform["worktree_root"]
        if not (isinstance(root, str) and root.strip()):
            problems.append("platform.worktree_root must be a path")
    return problems


def _get(data: dict, dotted: str):
    node = data
    for part in dotted.split("."):
        if isinstance(node, dict) and part in node:
            node = node[part]
        else:
            raise KeyError(dotted)
    return node


def _print_value(value) -> None:
    if isinstance(value, bool):
        print("true" if value else "false")
    elif value is None:
        print("none")
    elif isinstance(value, str):
        print(value)
    else:
        print(json.dumps(value, sort_keys=True))


def cli(argv) -> int:
    if len(argv) == 2 and argv[0] == "get":
        key = argv[1]
        cfg = load_config(trusted_root(os.getcwd()))
        if key == "this_host":
            _print_value(this_host(cfg) or "none")
            return 0
        if key.startswith("features."):
            value = feature(cfg, key[len("features."):])
            if value is None:
                sys.stderr.write(f"crew64_config: unknown feature {key}\n")
                return 1
            _print_value(value)
            return 0
        for source in (cfg, defaults()):
            try:
                _print_value(_get(source if source is not None else {}, key))
                return 0
            except KeyError:
                continue
        sys.stderr.write(f"crew64_config: no such key {key}\n")
        return 1
    if len(argv) == 2 and argv[0] == "check":
        try:
            with open(argv[1], encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            print(f"cannot read {argv[1]}: {exc}")
            return 1
        problems = check(data)
        for line in problems:
            print(line)
        return 1 if problems else 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(cli(sys.argv[1:]))
