#!/usr/bin/env bash
#
# Deletes targeted Cloud Run revisions that serve no traffic, then deletes
# their container images when no remaining revision uses them.
#
# A revision is kept when it has a share of traffic, or when its traffic cannot
# be read. If none report traffic, the latest ready revision is kept.
#
# Required variables:
#   GCP_PROJECT_ID  Target project.
#   GCP_REGION      Region the Cloud Run services run in.
#   DRY_RUN         "true" reports without deleting.
#   TARGET_ENV      Name used in the report heading.
#
# Appends to cleanup-summary.md and writes run_deleted and run_images_deleted
# to $GITHUB_OUTPUT.

set -euo pipefail

echo "" >> cleanup-summary.md
echo "## Cloud Run revisions ($TARGET_ENV)" >> cleanup-summary.md

finish() {
  echo "run_deleted=${RUN_DELETED:-0}" >> "$GITHUB_OUTPUT"
  echo "run_images_deleted=${IMAGES_DELETED:-0}" >> "$GITHUB_OUTPUT"
}

list_err=$(mktemp)
trap 'rm -f "$list_err"' EXIT

if ! SERVICES_JSON=$(gcloud run services list \
    --project="$GCP_PROJECT_ID" --region="$GCP_REGION" --format=json 2>"$list_err"); then
  echo "::warning::Could not list Cloud Run services in ${GCP_REGION}. $(tr '\n' ' ' < "$list_err")"
  echo "_Could not list Cloud Run services in ${GCP_REGION}._" >> cleanup-summary.md
  RUN_DELETED=0
  IMAGES_DELETED=0
  finish
  exit 0
fi

mapfile -t ALL_SERVICES < <(jq -r '.[].metadata.name // empty' <<<"$SERVICES_JSON")
case "$TARGET_ENV" in
  stage)
    SERVICES=()
    for SERVICE in "${ALL_SERVICES[@]}"; do
      [[ "$SERVICE" == onengo || "$SERVICE" == onengo-console ]] && SERVICES+=("$SERVICE")
    done
    ;;
  prod) SERVICES=() ;;
  *) SERVICES=("${ALL_SERVICES[@]}") ;;
esac

if [[ ${#SERVICES[@]} -eq 0 ]]; then
  echo "_No Cloud Run services to clean for $TARGET_ENV in ${GCP_REGION}._" >> cleanup-summary.md
  RUN_DELETED=0
  IMAGES_DELETED=0
  finish
  exit 0
fi

declare -A LIVE_IMAGE=()
DROP_IMAGES=()
RUN_DELETED=0

image_key() {
  local img="$1"
  if [[ "$img" == *@* ]]; then
    printf '%s\n' "${img##*@}"
  else
    printf '%s\n' "$img"
  fi
}

for SERVICE in "${SERVICES[@]}"; do
  [[ -z "$SERVICE" ]] && continue

  if ! DESC=$(gcloud run services describe "$SERVICE" \
      --project="$GCP_PROJECT_ID" --region="$GCP_REGION" --format=json 2>"$list_err"); then
    echo "::warning::Could not read traffic for $SERVICE. Keeping every revision. $(tr '\n' ' ' < "$list_err")"
    echo "| $SERVICE | Traffic could not be read; nothing deleted |" >> cleanup-summary.md
    continue
  fi

  LATEST=$(jq -r '.status.latestReadyRevisionName // empty' <<<"$DESC")
  mapfile -t KEEP < <(jq -r --arg latest "$LATEST" '
    .status.traffic[]?
    | select((.percent // 0) > 0)
    | if (.revisionName // "") != "" then .revisionName
      elif .latestRevision == true and $latest != "" then $latest
      else empty end
  ' <<<"$DESC")
  if [[ ${#KEEP[@]} -eq 0 && -n "$LATEST" ]]; then
    echo "::warning::No traffic targets for $SERVICE. Keeping the latest ready revision, $LATEST."
    KEEP=("$LATEST")
  fi
  if [[ ${#KEEP[@]} -eq 0 ]]; then
    echo "::warning::No serving revision of $SERVICE could be identified. Keeping all of them."
    echo "| $SERVICE | No serving revision identified; nothing deleted |" >> cleanup-summary.md
    continue
  fi

  declare -A KEEP_SET=()
  for rev in "${KEEP[@]}"; do
    [[ -n "$rev" ]] && KEEP_SET["$rev"]=1
  done

  if ! REVS=$(gcloud run revisions list --service="$SERVICE" \
      --project="$GCP_PROJECT_ID" --region="$GCP_REGION" --format=json 2>"$list_err"); then
    echo "::warning::Could not list revisions of $SERVICE. $(tr '\n' ' ' < "$list_err")"
    echo "| $SERVICE | Revisions could not be listed; nothing deleted |" >> cleanup-summary.md
    unset KEEP_SET
    continue
  fi

  TO_DELETE=()
  while IFS=$'\t' read -r REV IMAGE; do
    [[ -z "$REV" ]] && continue
    if [[ -n "${KEEP_SET[$REV]:-}" ]]; then
      if [[ -n "$IMAGE" ]]; then
        LIVE_IMAGE["$(image_key "$IMAGE")"]=1
      fi
    else
      TO_DELETE+=("$REV"$'\t'"$IMAGE")
    fi
  done < <(jq -r '.[] | [(.metadata.name // ""), (.spec.containers[0].image // "")] | @tsv' <<<"$REVS")

  unset KEEP_SET

  if [[ ${#TO_DELETE[@]} -eq 0 ]]; then
    echo "| $SERVICE | No revisions to delete |" >> cleanup-summary.md
    continue
  fi

  NAMES=()
  for row in "${TO_DELETE[@]}"; do
    NAMES+=("${row%%$'\t'*}")
  done
  echo "| $SERVICE | Deleting ${#TO_DELETE[@]} revision(s) with no traffic: ${NAMES[*]} |" >> cleanup-summary.md

  for row in "${TO_DELETE[@]}"; do
    REV="${row%%$'\t'*}"
    IMAGE="${row#*$'\t'}"
    if [[ "$DRY_RUN" == "false" ]]; then
      if gcloud run revisions delete "$REV" \
          --project="$GCP_PROJECT_ID" --region="$GCP_REGION" --quiet 2>"$list_err"; then
        RUN_DELETED=$(( RUN_DELETED + 1 ))
        [[ -n "$IMAGE" ]] && DROP_IMAGES+=("$IMAGE")
      else
        echo "::warning::Could not delete revision $REV. $(tr '\n' ' ' < "$list_err")"
      fi
    elif [[ -n "$IMAGE" ]]; then
      DROP_IMAGES+=("$IMAGE")
    fi
  done
done

declare -A SEEN=()
UNIQUE=()
for img in "${DROP_IMAGES[@]}"; do
  [[ -z "$img" ]] && continue
  key=$(image_key "$img")
  if [[ -n "${LIVE_IMAGE[$key]:-}" || -n "${SEEN[$key]:-}" ]]; then
    continue
  fi
  SEEN["$key"]=1
  UNIQUE+=("$img")
done

IMAGES_DELETED=0
if [[ ${#UNIQUE[@]} -eq 0 ]]; then
  echo "| images | No unused revision images |" >> cleanup-summary.md
else
  echo "| images | Deleting ${#UNIQUE[@]} image(s) no serving revision uses |" >> cleanup-summary.md
  if [[ "$DRY_RUN" == "false" ]]; then
    for img in "${UNIQUE[@]}"; do
      if gcloud artifacts docker images delete "$img" \
          --project="$GCP_PROJECT_ID" --delete-tags --quiet 2>"$list_err"; then
        IMAGES_DELETED=$(( IMAGES_DELETED + 1 ))
      else
        echo "::warning::Could not delete image $img. $(tr '\n' ' ' < "$list_err")"
      fi
    done
  fi
fi

finish
