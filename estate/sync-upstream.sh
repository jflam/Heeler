#!/bin/zsh
# Fast-forward main to upstream/main, push main to origin, and rebase the estate branch on top.
set -euo pipefail
cd "$(cd "$(dirname "$0")/.." && pwd)"

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "Working tree has uncommitted changes; commit or stash them first." >&2
  exit 1
fi

git fetch upstream
git checkout main
git merge --ff-only upstream/main
git push origin main
git checkout estate
git rebase main
echo "Synced main with upstream/main and rebased estate on top."
