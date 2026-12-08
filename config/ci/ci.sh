#!/usr/bin/env bash
# Starter checks written by crew64 harness-enable. Replace or extend with this
# project's real build, lint and test commands.
set -euo pipefail
# Runs from the repository root as the `ci` job of .github/workflows/ci.yml.
# Every stack found below runs, and the number that ran is counted. A failing
# check exits non-zero. When no stack ran, a warning is printed and the script
# exits 0: a brand-new empty repository must not be blocked from merging.
ran=0

# Node: package.json with a real test script (npm's "no test specified"
# placeholder does not count).
node_test=""
if [ -f package.json ]; then
  node_test="$(python3 -c 'import json,sys; p=json.load(open("package.json")); s=p.get("scripts", {}).get("test"); print(s if isinstance(s, str) else "")' 2>/dev/null || true)"
fi
if [ -n "$node_test" ] && ! printf '%s' "$node_test" | grep -q 'no test specified'; then
  echo "ci.sh: Node: running the test script"
  if [ -f pnpm-lock.yaml ]; then
    corepack enable
    pnpm install --frozen-lockfile
    pnpm test
  elif [ -f package-lock.json ]; then
    npm ci
    npm test
  else
    npm install
    npm test
  fi
  ran=$((ran + 1))
fi

# Python: a project file and at least one test.
py_project=0
{ [ -f pyproject.toml ] || [ -f setup.py ] || [ -f requirements.txt ]; } && py_project=1
# Dependency, virtualenv and metadata directories are pruned: a test folder
# inside node_modules or .venv is not this project's test suite.
find_project() {
  find . \( -name node_modules -o -name .venv -o -name venv -o -name .git \
    -o -name .tox -o -name __pycache__ \) -prune -o "$@" -print -quit 2>/dev/null
}
py_tests=0
[ -n "$(find_project -type d -name tests)" ] && py_tests=1
[ -n "$(find_project -type f \( -name 'test_*.py' -o -name '*_test.py' \))" ] && py_tests=1
if [ "$py_project" = 1 ] && [ "$py_tests" = 1 ]; then
  echo "ci.sh: Python: installing and running pytest"
  [ ! -f requirements.txt ] || python3 -m pip install -r requirements.txt
  if [ -f pyproject.toml ] || [ -f setup.py ]; then
    # Not every pyproject is installable; a failed editable install must not
    # hide the test result.
    if ! python3 -m pip install -e .; then
      echo "ci.sh: warning: python3 -m pip install -e . failed; continuing" >&2
    fi
  fi
  python3 -m pip install pytest
  python3 -m pytest
  ran=$((ran + 1))
fi

# Rust
if [ -f Cargo.toml ]; then
  echo "ci.sh: Rust: running cargo test"
  if [ -f Cargo.lock ]; then
    cargo test --locked
  else
    cargo test
  fi
  ran=$((ran + 1))
fi

# Go
if [ -f go.mod ]; then
  echo "ci.sh: Go: running go test ./..."
  go test ./...
  ran=$((ran + 1))
fi

if [ "$ran" = 0 ]; then
  echo "::warning::.github/ci.sh found no test suite; add this project's checks to it"
fi
