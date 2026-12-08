#!/usr/bin/env bash
# Record the Codex review verdict on one commit as a commit status that branch
# protection can require (decision 0011):
#
#   review-status.sh <owner/repo> <full head sha> --review-file <path> "<one-line description>"
#   review-status.sh <owner/repo> <full head sha> findings "<one-line description>"
#   review-status.sh <owner/repo> <full head sha> clean "no review required: <reason>"
#
# --review-file reads the reviewer's full review text and takes the verdict from
# its last non-empty line (trailing whitespace and CR stripped), which must be
# exactly `VERDICT: CLEAN <sha>` or `VERDICT: FINDINGS <sha>` with the full
# 40-character SHA equal to <full head sha>. Anything else refuses (exit 2) and
# posts nothing, so `clean` is never recorded by reading the review's prose.
# The positional `findings` is always allowed (recording a failure is safe); the
# positional `clean` only with a description starting `no review required: `
# (a trivial-tier task or a docs-only native diff).
#
# Posts context `codex-review` on that SHA through gh-bot: `success` for clean,
# `failure` for findings. A status is bound to one commit, so a new push to the
# branch has no `codex-review` status until its own review is recorded. Prints
# the state the API returned. GH_BOT overrides the gh-bot path (tests only).
{ set +x; } 2>/dev/null
set -euo pipefail
NO_REVIEW_PREFIX="no review required: "
usage() {
  {
    echo "usage: review-status.sh <owner/repo> <full head sha> --review-file <path> \"<one-line description>\""
    echo "       review-status.sh <owner/repo> <full head sha> findings \"<one-line description>\""
    echo "       review-status.sh <owner/repo> <full head sha> clean \"${NO_REVIEW_PREFIX}<reason>\""
  } >&2
  exit 2
}
refuse() { echo "review-status: $*" >&2; exit 2; }

[ "$#" -ge 4 ] || usage
repo="$1" sha="$2"
if [ "$3" = "--review-file" ]; then
  [ "$#" -eq 5 ] || usage
  mode=file review_file="$4" desc="$5"
else
  [ "$#" -eq 4 ] || usage
  mode=positional verdict="$3" desc="$4"
fi

[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || refuse "<owner/repo> must look like owner/name: $repo"
case "/$repo/" in */./*|*/../*) refuse "<owner/repo> must not contain . or .. as a part: $repo";; esac
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || refuse "the SHA must be a full 40-character lowercase hex commit id: $sha"
case "$desc" in
  ""|*$'\n'*|*$'\r'*) refuse "the description must be one non-empty line";;
esac
# GitHub accepts at most 140 characters here; refuse rather than truncate.
[ "${#desc}" -le 140 ] || refuse "the description is over 140 characters"

# Prints the review file's last non-empty line, with trailing whitespace and CR stripped.
last_line() {
  local line last=""
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] && last="$line"
  done < "$1"
  printf '%s' "$last"
}

if [ "$mode" = file ]; then
  [ -f "$review_file" ] && [ -r "$review_file" ] || refuse "cannot read the review file: $review_file"
  line="$(last_line "$review_file")" || refuse "cannot read the review file: $review_file"
  case "$line" in
    VERDICT:*) ;;
    *) refuse "no verdict line: the review's last non-empty line must be 'VERDICT: CLEAN <sha>' or 'VERDICT: FINDINGS <sha>'; ask the reviewer to end its review with it. Last line: ${line:-<empty file>}";;
  esac
  [[ "$line" =~ ^VERDICT:\ (CLEAN|FINDINGS)\ ([0-9a-f]{40})$ ]] \
    || refuse "malformed verdict line (want exactly 'VERDICT: CLEAN|FINDINGS <full 40-character lowercase sha>'): $line"
  word="${BASH_REMATCH[1]}" named="${BASH_REMATCH[2]}"
  [ "$named" = "$sha" ] || refuse "SHA mismatch: the verdict line names $named but the head to record is $sha"
  case "$word" in
    CLEAN) state=success;;
    FINDINGS) state=failure;;
  esac
else
  case "$verdict" in
    findings) state=failure;;
    clean)
      case "$desc" in
        "$NO_REVIEW_PREFIX"*) state=success;;
        *) refuse "a positional clean is only for '${NO_REVIEW_PREFIX}<reason>'; record a review's verdict with --review-file <path to the full review text>";;
      esac;;
    *) refuse "the verdict must be --review-file <path>, findings, or clean: $verdict";;
  esac
fi

bot="${GH_BOT:-$(cd "$(dirname "$(readlink -f "$0")")" && pwd)/gh-bot}"
"$bot" api --method POST "repos/$repo/statuses/$sha" \
  -f state="$state" -f context=codex-review -f description="$desc" --jq .state
