#!/usr/bin/env bash
#
# Empties the Artifact Registry repository that this environment deploys through.
# Used by .github/workflows/wc-reusable-cleanup.yml, after a finished deploy.
#
# Nothing else pulls these images. App Engine does not need them once a deploy is
# complete, and Cloud Run serves from its own copy of a serving revision's image.
#
# Each environment empties only its own repository. Stage and prod share a
# project, and this stops one from deleting an image the other is still deploying.
#
# Required variables:
#   GCP_PROJECT_ID  Target project.
#   GCP_REGION      Region of the repository.
#   TARGET_ENV      stage or prod.
#   DRY_RUN         "true" reports without deleting.
#
# Appends to cleanup-summary.md and writes ar_deleted to $GITHUB_OUTPUT.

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

case "$TARGET_ENV" in
  stage) REPO=cloud-run-source-deploy ;;
  prod)  REPO=gae-standard ;;
  *) echo "_No repository is set for '$TARGET_ENV'; nothing deleted._" >> cleanup-summary.md; finish ;;
esac

if ! ROWS=$(gcloud artifacts docker images list \
    "${GCP_REGION}-docker.pkg.dev/${GCP_PROJECT_ID}/${REPO}" \
    --include-tags \
    --format='value(IMAGE,DIGEST)' 2>"$err"); then
  fail "Could not list images in $REPO."
  finish
fi

COUNT=$(grep -c 'sha256:' <<<"$ROWS" || true)
echo "| $REPO | Images to delete: $COUNT |" >> cleanup-summary.md

if [[ "$DRY_RUN" == "false" ]]; then
  while read -r IMAGE DIGEST; do
    [[ -z "$IMAGE" || -z "$DIGEST" ]] && continue
    if gcloud artifacts docker images delete "${IMAGE}@${DIGEST}" \
        --project="$GCP_PROJECT_ID" --delete-tags --quiet 2>"$err"; then
      AR_DELETED=$(( AR_DELETED + 1 ))
    else
      fail "Could not delete ${IMAGE}@${DIGEST}."
    fi
  done <<< "$ROWS"
fi

finish
