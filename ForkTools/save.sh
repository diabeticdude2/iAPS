#!/bin/bash
# Saves the fork's work to git (local only — nothing is pushed).
# Usage: ForkTools/save.sh "what changed"
# Adds: every changed file git already tracks, plus NEW files in FreeAPS/Sources, ForkTools and FORK_GUIDE.md.
# Leaves out: the pump/CGM library folders' own local edits, and anything else new (so stray files never slip in).
set -e
cd "$(dirname "$0")/.."
MSG="${1:-}"
[ -n "$MSG" ] || { echo 'Usage: ForkTools/save.sh "what changed"'; exit 1; }
git add -u
git add FreeAPS/Sources ForkTools FORK_GUIDE.md 2>/dev/null || true
if git diff --cached --quiet; then echo "Nothing to save — everything is already in git."; exit 0; fi
echo "Saving these files:"
git diff --cached --name-status | sed 's/^/  /'
git commit -q -m "$MSG" -m "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
echo "Saved: $(git log -1 --format='%h %s')"
other=$(git status --short | grep -v '^ m ' || true)
[ -z "$other" ] || { echo "Not saved (check with Claude if unsure):"; echo "$other" | sed 's/^/  /'; }
