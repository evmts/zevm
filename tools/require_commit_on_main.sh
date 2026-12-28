#!/usr/bin/env bash
# Fails unless GITHUB_SHA is on main. release.yml runs this before it builds and
# again before it publishes. Any commit on main qualifies, not only the newest:
# a release takes hours, and main moves in that time.
set -euo pipefail
status=$(gh api "repos/$GITHUB_REPOSITORY/compare/$GITHUB_SHA...main" --jq .status)
case "$status" in
  ahead | identical) echo "$GITHUB_SHA is on main ($status)" ;;
  *) echo "::error::$GITHUB_SHA is not on main (compare: ${status:-no answer})"; exit 1 ;;
esac
