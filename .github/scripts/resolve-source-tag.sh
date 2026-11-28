#!/usr/bin/env bash
# Prints the commit a tag in the source repository points at.
#
#   bash .github/scripts/resolve-source-tag.sh <tag>
#
# Required: GH_TOKEN (read access to SOURCE_REPO), SOURCE_REPO (<owner>/<name>).

set -euo pipefail

tag="${1:?Usage: resolve-source-tag.sh <tag>}"
if ! ref="$(gh api "repos/$SOURCE_REPO/git/ref/tags/$tag" 2>/dev/null)"; then
  echo "::error::Tag $tag does not exist in $SOURCE_REPO." >&2
  exit 1
fi
type="$(jq -r .object.type <<<"$ref")"
sha="$(jq -r .object.sha <<<"$ref")"
# An annotated tag points at a tag object, which points at the commit.
if [ "$type" = tag ]; then
  sha="$(gh api "repos/$SOURCE_REPO/git/tags/$sha" --jq .object.sha)"
fi
if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
  echo "::error::Tag $tag in $SOURCE_REPO does not resolve to a commit." >&2
  exit 1
fi
echo "$sha"
