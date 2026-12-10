#!/bin/bash
#
# release-notes.sh — write the release notes for a tag from its commits.
#
# Usage: Scripts/release-notes.sh vX.Y.Z   (prints to stdout)
#
# GitHub's --generate-notes only lists merged pull requests. Shunt commits go
# straight to main, so that produced an empty "Full Changelog" link and
# nothing else. Here the notes come from the commit messages between the
# previous tag and this one.
#
# Rules:
#   • feat / fix / perf / refactor commits are included (subject + body).
#   • chore, docs, test, ci, build and style commits are housekeeping — skipped.
#   • Trailers (Co-Authored-By, Claude-Session, Signed-off-by) are dropped.
#   • Output is plain text that also reads well as Markdown: Shunt's About
#     tab shows the notes verbatim.
#
# To hand-write the notes for one release instead, create
# docs/release-notes/vX.Y.Z.md — it is used as-is.

set -euo pipefail

TAG="${1:?usage: release-notes.sh vX.Y.Z}"
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
GH_REPO="craraque/shunt"
cd "$PROJECT_DIR"

OVERRIDE="docs/release-notes/$TAG.md"
if [[ -f "$OVERRIDE" ]]; then
    cat "$OVERRIDE"
    exit 0
fi

git rev-parse "$TAG" >/dev/null 2>&1 || { echo "ERROR: tag $TAG not found" >&2; exit 1; }
PREV="$(git describe --tags --abbrev=0 "$TAG^" 2>/dev/null || true)"
if [[ -n "$PREV" ]]; then
    RANGE="$PREV..$TAG"
else
    RANGE="$TAG"
fi

COUNT=0
for sha in $(git log --reverse --format=%H "$RANGE"); do
    subject="$(git log -1 --format=%s "$sha")"
    if [[ ! "$subject" =~ ^(feat|fix|perf|refactor)(\([^\)]*\))?!?:\  ]]; then
        continue
    fi
    title="${subject#*: }"
    body="$(git log -1 --format=%b "$sha" | grep -v -E '^(Co-Authored-By|Claude-Session|Signed-off-by):' || true)"

    if [[ "$COUNT" -gt 0 ]]; then
        echo
        echo
    fi
    echo "$title"
    if [[ -n "${body//[[:space:]]/}" ]]; then
        echo
        # cat -s squeezes the blank lines left behind by removed trailers.
        printf '%s\n' "$body" | cat -s
    fi
    COUNT=$((COUNT + 1))
done

if [[ "$COUNT" -eq 0 ]]; then
    echo "Maintenance release."
fi

if [[ -n "$PREV" ]]; then
    echo
    echo "Full changelog: https://github.com/$GH_REPO/compare/$PREV...$TAG"
fi
