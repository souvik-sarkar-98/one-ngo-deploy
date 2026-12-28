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
# Untagged images are picked from the listed columns, not with --filter="tags=''",
# which matched nothing.
#
# Required variables:
#   GCP_PROJECT_ID  Target project.
#   GCP_REGION      Region the Cloud Run services run in.
#   DRY_RUN         "true" reports without deleting.
#
# Appends to cleanup-summary.md and writes ar_deleted to $GITHUB_OUTPUT.
# No repositories is reported and is not a failure. A repository or revision list
# that cannot be read, or an image that cannot be deleted, fails the step.

set -euo pipefail

echo "" >> cleanup-summary.md
echo "## Artifact Registry" >> cleanup-summary.md

err=$(mktemp)
trap 'rm -f "$err"' EXIT

AR_DELETED=0
FAILED=0

finish() {
  echo "ar_deleted=$AR_DELETED" >> "$GITHUB_OUTPUT"
  exit "$FAILED"
}

fail() {
  echo "::error::$1 $(tr '\n' ' ' < "$err")"
  echo "_${1}_" >> cleanup-summary.md
  FAILED=1
}

if ! REPOS=$(gcloud artifacts repositories list \
    --project="$GCP_PROJECT_ID" \
    --format='value(name)' 2>"$err"); then
  fail "Could not list Artifact Registry repositories."
  finish
fi

if [[ -z "$REPOS" ]]; then
  echo "_No Artifact Registry repositories found._" >> cleanup-summary.md
  finish
fi

# Every digest a revision in this region refers to, whether it names the image
# by digest or only reports it in status.imageDigest.
if ! REVISION_IMAGES=$(gcloud run revisions list \
    --project="$GCP_PROJECT_ID" --region="$GCP_REGION" \
    --format='value(spec.containers[0].image,status.imageDigest)' 2>"$err"); then
  fail "Could not read Cloud Run revisions; no images were deleted."
  finish
fi
IN_USE=$(grep -oE 'sha256:[0-9a-f]{64}' <<<"$REVISION_IMAGES" | sort -u || true)

while IFS= read -r REPO; do
  [[ -z "$REPO" ]] && continue
  REPO_PATH="${REPO##*/repositories/}"
  # The list command needs LOCATION-docker.pkg.dev/PROJECT/REPOSITORY. The name
  # from "repositories list" may be short or a full resource path.
  if [[ "$REPO" == projects/*/locations/*/repositories/* ]]; then
    LOCATION="${REPO#*/locations/}"
    LOCATION="${LOCATION%%/*}"
  else
    LOCATION="$GCP_REGION"
  fi

  if ! FORMAT=$(gcloud artifacts repositories describe "$REPO_PATH" \
      --project="$GCP_PROJECT_ID" --location="$LOCATION" \
      --format='value(format)' 2>"$err"); then
    fail "Could not read repository $REPO_PATH."
    continue
  fi
  [[ "$FORMAT" == DOCKER ]] || continue

  if ! IMAGES=$(gcloud artifacts docker images list \
      "${LOCATION}-docker.pkg.dev/${GCP_PROJECT_ID}/${REPO_PATH}" \
      --include-tags \
      --format='value(IMAGE,DIGEST,TAGS)' 2>"$err"); then
    fail "Could not list images in $REPO_PATH."
    continue
  fi

  # An untagged row has only two columns: image and digest.
  UNTAGGED=$(awk 'NF==2 {print $1, $2}' <<<"$IMAGES")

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
          --project="$GCP_PROJECT_ID" --delete-tags --quiet 2>"$err"; then
        AR_DELETED=$(( AR_DELETED + 1 ))
      else
        fail "Could not delete $img."
      fi
    done
  fi
done <<< "$REPOS"

finish
