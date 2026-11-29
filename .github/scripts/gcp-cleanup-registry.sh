#!/usr/bin/env bash
#
# Deletes untagged Artifact Registry images across every repository, except
# images a Cloud Run revision still uses.
# Used by .github/workflows/wc-reusable-cleanup.yml.
#
# A source-deployed Cloud Run image keeps its tag only on the newest build. After
# traffic goes back to an older revision, the image that is serving is untagged,
# so "untagged" alone is not safe. An image is kept when its digest appears in
# any existing Cloud Run revision. If the revisions cannot be read, nothing is
# deleted.
#
# Required variables:
#   GCP_PROJECT_ID  Target project.
#   GCP_REGION      Region the Cloud Run services run in.
#   DRY_RUN         "true" reports without deleting.
#
# Appends to cleanup-summary.md and writes ar_deleted to $GITHUB_OUTPUT.
# No repositories, or the API not enabled, is reported and is not a failure.

set -euo pipefail

echo "" >> cleanup-summary.md
echo "## Artifact Registry" >> cleanup-summary.md

REPOS=$(gcloud artifacts repositories list \
  --project="$GCP_PROJECT_ID" \
  --format='value(name)' 2>/dev/null || echo "")

if [[ -z "$REPOS" ]]; then
  echo "_No Artifact Registry repositories found._" >> cleanup-summary.md
  echo "ar_deleted=0" >> "$GITHUB_OUTPUT"
  exit 0
fi

# Every digest a revision in this region refers to, whether it names the image
# by digest or only reports it in status.imageDigest.
if ! REVISION_IMAGES=$(gcloud run revisions list \
    --project="$GCP_PROJECT_ID" --region="$GCP_REGION" \
    --format='value(spec.containers[0].image,status.imageDigest)' 2>/dev/null); then
  echo "::warning::Could not read Cloud Run revisions, so no image is known to be unused. Deleting nothing."
  echo "_Could not read Cloud Run revisions; no images were deleted._" >> cleanup-summary.md
  echo "ar_deleted=0" >> "$GITHUB_OUTPUT"
  exit 0
fi
IN_USE=$(grep -oE 'sha256:[0-9a-f]{64}' <<<"$REVISION_IMAGES" | sort -u || true)

AR_DELETED=0
while IFS= read -r REPO; do
  [[ -z "$REPO" ]] && continue
  REPO_PATH="${REPO##*/repositories/}"

  # Tags are only listed with --include-tags, so the filter needs it.
  UNTAGGED=$(gcloud artifacts docker images list "$REPO" \
    --project="$GCP_PROJECT_ID" \
    --include-tags \
    --filter="tags=''" \
    --format='value(IMAGE,DIGEST)' 2>/dev/null || echo "")

  TO_DELETE=()
  KEPT=0
  while read -r IMAGE DIGEST; do
    [[ -z "$IMAGE" || -z "$DIGEST" ]] && continue
    if grep -qxF "$DIGEST" <<<"$IN_USE"; then
      KEPT=$(( KEPT + 1 ))
    else
      TO_DELETE+=("${IMAGE}@${DIGEST}")
    fi
  done <<< "$UNTAGGED"

  echo "| $REPO_PATH | Untagged images to delete: ${#TO_DELETE[@]}; kept because a revision uses them: $KEPT |" >> cleanup-summary.md

  if [[ "$DRY_RUN" == "false" ]]; then
    for img in "${TO_DELETE[@]}"; do
      if gcloud artifacts docker images delete "$img" \
          --project="$GCP_PROJECT_ID" --delete-tags --quiet 2>/dev/null; then
        AR_DELETED=$(( AR_DELETED + 1 ))
      fi
    done
  fi
done <<< "$REPOS"

echo "ar_deleted=$AR_DELETED" >> "$GITHUB_OUTPUT"
