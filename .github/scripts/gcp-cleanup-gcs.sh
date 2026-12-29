#!/usr/bin/env bash
#
# Deletes uploaded source files from the bucket this environment deploys through.
# Used by .github/workflows/wc-reusable-cleanup.yml.
#
#   stage  Cloud Run source uploads   run-sources-<project>-<region>
#   prod   App Engine staging files   staging.<project>.appspot.com
#
# Required variables:
#   GCP_PROJECT_ID  Target project.
#   GCP_REGION      Region the Cloud Run services run in.
#   TARGET_ENV      stage or prod.
#   STALE_DAYS      Delete files older than this many days. 0 deletes everything.
#   DRY_RUN         "true" reports without deleting.
#
# Appends to cleanup-summary.md and writes gcs_deleted to $GITHUB_OUTPUT.

set -euo pipefail

echo "" >> cleanup-summary.md
echo "## Source buckets" >> cleanup-summary.md

err=$(mktemp)
trap 'rm -f "$err"' EXIT

DELETED=0
FAILED=0

finish() {
  echo "gcs_deleted=$DELETED" >> "$GITHUB_OUTPUT"
  exit "$FAILED"
}

fail() {
  echo "::error::$1 $(tr '\n' ' ' < "$err")"
  echo "_${1}_" >> cleanup-summary.md
  FAILED=1
}

case "$TARGET_ENV" in
  stage) BUCKET="run-sources-${GCP_PROJECT_ID}-${GCP_REGION}" ;;
  prod)  BUCKET="staging.${GCP_PROJECT_ID}.appspot.com" ;;
  *) echo "_No bucket is set for '$TARGET_ENV'; nothing deleted._" >> cleanup-summary.md; finish ;;
esac

CUTOFF_DATE=$(date -u -d "${STALE_DAYS} days ago" '+%Y-%m-%dT%H:%M:%SZ')

if ! LISTING=$(gsutil ls -l "gs://${BUCKET}/**" 2>"$err"); then
  if grep -q 'matched no objects' "$err"; then
    LISTING=""
  elif grep -qiE 'BucketNotFoundException|bucket does not exist' "$err"; then
    echo "::warning::Bucket gs://${BUCKET} does not exist; skipping stale-file cleanup."
    echo "| $BUCKET | Bucket does not exist; cleanup skipped |" >> cleanup-summary.md
    finish
  else
    fail "Could not list gs://${BUCKET}."
    finish
  fi
fi

STALE_FILES=$(awk -v cutoff="$CUTOFF_DATE" 'NF==3 && $2 <= cutoff {print $3}' <<<"$LISTING")
COUNT=$(grep -c '^gs://' <<<"$STALE_FILES" || true)
echo "| $BUCKET | Files to delete: $COUNT |" >> cleanup-summary.md

if [[ "$DRY_RUN" == "false" ]]; then
  while read -r f; do
    [[ -z "$f" ]] && continue
    if gsutil rm "$f" 2>"$err"; then
      DELETED=$(( DELETED + 1 ))
    else
      fail "Could not delete $f."
    fi
  done <<< "$STALE_FILES"
fi

finish
