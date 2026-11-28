#!/usr/bin/env bash
# Points one project's Workload Identity Federation provider at this deploy
# repository. Run it once per project: the stage project with ENVIRONMENT=stage,
# the production project with ENVIRONMENT=prod.
#
#   PROJECT=<gcp-project-id> POOL=<pool-id> PROVIDER=<provider-id> \
#   DEPLOY_SA=<deploy service account email, the GCP_SERVICE_ACCOUNT variable> \
#   DEPLOY_REPO=<owner>/one-ngo-deploy REPO_ID=<number> OWNER_ID=<number> ENVIRONMENT=stage \
#   MODE=transition OLD_REPO=<owner>/one-ngo \
#   bash setup/gcp-wif.sh
#
# MODE=transition  the provider accepts this repository, and also whatever its
#                  current condition accepts (the old repository), so the old
#                  workflows keep working until the new ones have deployed once.
# MODE=final       only this repository. Also removes OLD_REPO's binding on DEPLOY_SA.
#
# The new condition accepts a token only when all of these hold:
#   - the numeric repository and owner IDs are this repository's. A repository
#     recreated under the same name gets a different ID and is refused;
#   - the workflow runs from main (the environments accept no other branch);
#   - the job runs in ENVIRONMENT, so only jobs gated by that GitHub environment
#     (its reviewers, its branch rule) can reach this project.
#
# Needs gcloud (signed in with rights on the pool and the service account) and
# the two numeric IDs of this repository, REPO_ID and OWNER_ID. Read them in a
# browser from https://api.github.com/repos/<owner>/one-ngo-deploy (the first
# "id", and the "id" inside "owner"), as Step 1 of the setup guide explains.

set -euo pipefail

: "${PROJECT:?}" "${POOL:?}" "${PROVIDER:?}" "${DEPLOY_SA:?}" "${DEPLOY_REPO:?}" "${ENVIRONMENT:?Set ENVIRONMENT to stage or prod}"
MODE="${MODE:-transition}"
case "$ENVIRONMENT" in stage|prod) ;; *) echo "ENVIRONMENT must be stage or prod." >&2; exit 1 ;; esac
case "$MODE" in transition|final) ;; *) echo "MODE must be transition or final." >&2; exit 1 ;; esac

: "${REPO_ID:?Set REPO_ID to the numeric ID of the deploy repository (Step 1 of the setup guide).}"
: "${OWNER_ID:?Set OWNER_ID to the numeric ID of the repository owner (Step 1 of the setup guide).}"
repo_id="$REPO_ID"
owner_id="$OWNER_ID"
case "$repo_id$owner_id" in *[!0-9]*) echo "REPO_ID and OWNER_ID must be plain numbers." >&2; exit 1 ;; esac
number="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')"
pool="projects/$number/locations/global/workloadIdentityPools/$POOL"
describe() {
  gcloud iam workload-identity-pools providers describe "$PROVIDER" \
    --project "$PROJECT" --location global --workload-identity-pool "$POOL" --format="value($1)"
}

current="$(describe attributeCondition)"
echo "Current condition: ${current:-none}"
echo "Current mapping:   $(describe attributeMapping)"

condition="assertion.repository_id == '$repo_id' && assertion.repository_owner_id == '$owner_id' && assertion.ref == 'refs/heads/main' && assertion.environment == '$ENVIRONMENT'"
if [ "$MODE" = transition ] && [ -n "$current" ] && [[ "$current" != *"'$repo_id'"* ]]; then
  condition="($condition) || ($current)"
elif [ "$MODE" = transition ] && [[ "$current" == *"'$repo_id'"* ]]; then
  echo "The condition already names this repository; leaving it as it is."
  condition="$current"
fi

# The mapping is replaced, not merged. attribute.repository is what the
# service-account binding below matches on; set MAPPING to keep anything else
# the current mapping above shows.
MAPPING="${MAPPING:-google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_id=assertion.repository_id,attribute.ref=assertion.ref,attribute.environment=assertion.environment}"
gcloud iam workload-identity-pools providers update-oidc "$PROVIDER" \
  --project "$PROJECT" --location global --workload-identity-pool "$POOL" \
  --attribute-mapping="$MAPPING" \
  --attribute-condition="$condition" --quiet

member() { echo "principalSet://iam.googleapis.com/$pool/attribute.repository/$1"; }

gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" --project "$PROJECT" \
  --role roles/iam.workloadIdentityUser --member "$(member "$DEPLOY_REPO")" --quiet >/dev/null
echo "Bound $DEPLOY_REPO to $DEPLOY_SA"

if [ "$MODE" = final ] && [ -n "${OLD_REPO:-}" ]; then
  gcloud iam service-accounts remove-iam-policy-binding "$DEPLOY_SA" --project "$PROJECT" \
    --role roles/iam.workloadIdentityUser --member "$(member "$OLD_REPO")" --quiet >/dev/null || true
  echo "Removed $OLD_REPO from $DEPLOY_SA"
fi

echo "Provider $PROVIDER now accepts: $condition"
