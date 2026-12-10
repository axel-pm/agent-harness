#!/usr/bin/env bash
# This repository is public: a client's name must never reach it. Fails if one appears in what it holds or is about to
# publish: commit messages, author fields, file paths and contents, removed lines included (history keeps them).
#
# The names are kept outside every repository, one per line, matched as whole words in any case (# starts a comment):
#   ${CLIENT_NAMES_FILE:-~/.claude/private/client-names.txt}
#
# Usage: scripts/no-client-names.sh              the tracked files and every branch's history
#        scripts/no-client-names.sh <range>      only the commits in <range>, e.g. origin/main..HEAD
#        scripts/no-client-names.sh --pre-push   as a git pre-push hook: the commits each pushed ref adds
# Exit: 0 clean, 1 a name found, 2 no list (a hook blocks on 2: unchecked is not clean).
set -uo pipefail

# Linked as .git/hooks/pre-push, git calls it with the remote's name and URL: check the pushed refs instead.
[ "$(basename "$0")" = pre-push ] && set -- --pre-push

LIST="${CLIENT_NAMES_FILE:-$HOME/.claude/private/client-names.txt}"
names=$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LIST" 2>/dev/null)
if [ -z "$names" ]; then
  echo "no-client-names: no list at $LIST, so nothing was checked." >&2
  exit 2
fi
cd "$(git rev-parse --show-toplevel)" || exit 2

# Everything a range of commits publishes.
published() {  # published <rev-list args...>
  git log --format='%an %ae%n%cn %ce%n%B' "$@"
  git log --format= --name-only "$@"
  git log --format= -p "$@"
}
found() { grep -n -i -w -F -f <(printf '%s\n' "$names"); }

case "${1:-}" in
  --pre-push)
    zero=0000000000000000000000000000000000000000
    hits=""
    while read -r _ local_sha _ remote_sha; do
      [ "$local_sha" = "$zero" ] && continue  # a deletion publishes nothing
      if [ "$remote_sha" = "$zero" ]; then range=("$local_sha" --not --remotes); else range=("$remote_sha..$local_sha"); fi
      hits+=$(published "${range[@]}" | found)
    done
    ;;
  "")
    hits=$( { git grep -I -i -w -F -f <(printf '%s\n' "$names") HEAD --; git ls-files | found; published --branches --remotes --tags | found; } )
    ;;
  *)
    hits=$(published "$1" | found)
    ;;
esac

if [ -n "$hits" ]; then
  echo "no-client-names: a client's name is in what this public repository would publish:" >&2
  printf '%s\n' "$hits" | cut -c1-200 >&2
  echo "Replace it with an invented or generic name. Nothing was pushed." >&2
  exit 1
fi
exit 0
