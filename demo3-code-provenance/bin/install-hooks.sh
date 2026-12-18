#!/usr/bin/env bash
# Install the provenance hooks (prepare-commit-msg, post-commit) and the trailer helper into a repository.
#   install-hooks.sh [repo-path]
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="${1:-.}"
HOOKS="$(git -C "$REPO" rev-parse --absolute-git-dir)/hooks"
mkdir -p "$HOOKS"
cp "$SRC/hooks/prepare-commit-msg" "$HOOKS/prepare-commit-msg"
cp "$SRC/hooks/post-commit" "$HOOKS/post-commit"
cp "$SRC/bin/ai-provenance-trailers.py" "$HOOKS/ai-provenance-trailers.py"
chmod +x "$HOOKS/prepare-commit-msg" "$HOOKS/post-commit" "$HOOKS/ai-provenance-trailers.py"
echo "installed prepare-commit-msg and post-commit in $HOOKS"
