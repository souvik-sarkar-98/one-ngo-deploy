#!/usr/bin/env bash
# Production only ships what already went through stage. Passes when this
# repository has a stage/<VERSION>-develop.N tag (pushed after a successful stage
# deploy) whose source commit is SOURCE_SHA or one of its ancestors.
#
# Required: GH_TOKEN (read access to SOURCE_REPO), SOURCE_REPO, VERSION (1.2.0), SOURCE_SHA.

set -euo pipefail

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::A production version looks like 1.2.0, not '$VERSION'."
  exit 1
fi
here="$(dirname "$0")"

git fetch --tags --force --quiet origin
mapfile -t staged < <(git tag --list "stage/$VERSION-develop.*" | sort -V -r)
if [ "${#staged[@]}" -eq 0 ]; then
  echo "::error::No stage/$VERSION-develop.N tag here, so $VERSION has never been deployed to stage. Deploy it to stage first."
  exit 1
fi

for tag in "${staged[@]}"; do
  stage_version="${tag#stage/}"
  stage_sha="$(bash "$here/resolve-source-tag.sh" "$stage_version")"
  # "ahead" or "identical": the stage commit is in the production commit's history.
  status="$(gh api "repos/$SOURCE_REPO/compare/$stage_sha...$SOURCE_SHA" --jq .status)"
  if [ "$status" = ahead ] || [ "$status" = identical ]; then
    echo "Stage proof: $stage_version (${stage_sha::10}) is in the history of ${SOURCE_SHA::10}."
    echo "### Stage proof: \`$stage_version\` was deployed to stage" >> "$GITHUB_STEP_SUMMARY"
    exit 0
  fi
done

echo "::error::None of ${staged[*]} is in the history of $VERSION (${SOURCE_SHA::10}). Merge develop into main with a merge commit or fast-forward, not a squash."
exit 1
