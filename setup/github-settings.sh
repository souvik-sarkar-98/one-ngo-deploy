#!/usr/bin/env bash
# Applies the GitHub settings this deploy repository relies on. Run it once after
# creating the repository, and again whenever you want to put the settings back.
# Every call is idempotent.
#
#   DEPLOY_REPO=<owner>/one-ngo-deploy \
#   SOURCE_REPO=<owner>/one-ngo \
#   PROD_REVIEWERS="alice bob" \
#   bash setup/github-settings.sh
#
# Optional:
#   REQUIRED_APPROVALS   approvals a pull request to main needs (default 1; use 0 if you work alone)
#   WITH_PERF=true       also create the perf environment (performance tests only; like stage, no reviewer)
#
# Needs the GitHub CLI (gh), signed in as a repository admin.
#
# Secrets are not set here. The script ends by listing the ones each environment
# needs and the gh commands to set them, so no secret value passes through this file.

set -euo pipefail

: "${DEPLOY_REPO:?Set DEPLOY_REPO to <owner>/<name> of this repository.}"
: "${SOURCE_REPO:?Set SOURCE_REPO to <owner>/<name> of the private source repository.}"
: "${PROD_REVIEWERS:?Set PROD_REVIEWERS to one or more GitHub user names, separated by spaces.}"
REQUIRED_APPROVALS="${REQUIRED_APPROVALS:-1}"
WITH_PERF="${WITH_PERF:-false}"

for repo in "$DEPLOY_REPO" "$SOURCE_REPO"; do
  [[ "$repo" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || { echo "'$repo' is not <owner>/<name>." >&2; exit 1; }
done
case "$REQUIRED_APPROVALS" in ''|*[!0-9]*) echo "REQUIRED_APPROVALS must be a number." >&2; exit 1 ;; esac
case "$WITH_PERF" in true|false) ;; *) echo "WITH_PERF must be true or false." >&2; exit 1 ;; esac

visibility="$(gh api "repos/$DEPLOY_REPO" --jq .visibility)"
if [ "$visibility" != public ]; then
  echo "$DEPLOY_REPO is $visibility. Environments with required reviewers are free only on public repositories." >&2
  exit 1
fi

echo "Actions: only GitHub-owned actions and google-github-actions/*"
gh api -X PUT "repos/$DEPLOY_REPO/actions/permissions" \
  -F enabled=true -f allowed_actions=selected >/dev/null
gh api -X PUT "repos/$DEPLOY_REPO/actions/permissions/selected-actions" --input - >/dev/null <<'JSON'
{ "github_owned_allowed": true, "verified_allowed": false, "patterns_allowed": ["google-github-actions/*"] }
JSON

echo "Actions: GITHUB_TOKEN read-only by default, and it may not approve pull requests"
gh api -X PUT "repos/$DEPLOY_REPO/actions/permissions/workflow" \
  -f default_workflow_permissions=read -F can_approve_pull_request_reviews=false >/dev/null

echo "Actions: every outside contributor's workflow run waits for approval"
gh api -X PUT "repos/$DEPLOY_REPO/actions/permissions/fork-pr-contributor-approval" \
  -f approval_policy=all_external_contributors >/dev/null

reviewers='[]'
for name in $PROD_REVIEWERS; do
  id="$(gh api "users/$name" --jq .id)"
  reviewers="$(jq -c --argjson id "$id" '. + [{"type":"User","id":$id}]' <<<"$reviewers")"
done
count="$(jq length <<<"$reviewers")"
# A lone reviewer must be able to approve their own run, or nothing could deploy.
prevent_self_review=false
[ "$count" -ge 2 ] && prevent_self_review=true

environment() {
  local name="$1" body="$2"
  echo "Environment $name"
  gh api -X PUT "repos/$DEPLOY_REPO/environments/$name" --input - >/dev/null <<<"$body"
  # Deployments only from main, so a pushed branch cannot reach the environment secrets.
  if ! gh api "repos/$DEPLOY_REPO/environments/$name/deployment-branch-policies" \
      --jq '.branch_policies[] | select(.type == "branch") | .name' | grep -qx main; then
    gh api -X POST "repos/$DEPLOY_REPO/environments/$name/deployment-branch-policies" \
      -f name=main -f type=branch >/dev/null
  fi
  gh variable set SOURCE_REPO --repo "$DEPLOY_REPO" --env "$name" --body "$SOURCE_REPO"
}

branch_policy='{"protected_branches": false, "custom_branch_policies": true}'
environment stage "$(jq -n --argjson b "$branch_policy" '{deployment_branch_policy: $b}')"
environment prod "$(jq -n --argjson b "$branch_policy" --argjson r "$reviewers" --argjson p "$prevent_self_review" \
  '{deployment_branch_policy: $b, reviewers: $r, prevent_self_review: $p}')"
# Performance tests only: it never holds OWNER_DATABASE_URL or any other deploy secret.
if [ "$WITH_PERF" = true ]; then
  environment perf "$(jq -n --argjson b "$branch_policy" '{deployment_branch_policy: $b}')"
fi

echo "Ruleset: main needs a pull request, no force push, no deletion"
ruleset="$(jq -n --argjson n "$REQUIRED_APPROVALS" '{
  name: "main",
  target: "branch",
  enforcement: "active",
  conditions: { ref_name: { include: ["~DEFAULT_BRANCH"], exclude: [] } },
  rules: [
    { type: "deletion" },
    { type: "non_fast_forward" },
    { type: "pull_request", parameters: {
        required_approving_review_count: $n,
        require_code_owner_review: ($n > 0),
        dismiss_stale_reviews_on_push: true,
        require_last_push_approval: ($n > 0),
        required_review_thread_resolution: false } }
  ]
}')"
existing="$(gh api "repos/$DEPLOY_REPO/rulesets" --jq '.[] | select(.name == "main") | .id')"
if [ -n "$existing" ]; then
  gh api -X PUT "repos/$DEPLOY_REPO/rulesets/$existing" --input - >/dev/null <<<"$ruleset"
else
  gh api -X POST "repos/$DEPLOY_REPO/rulesets" --input - >/dev/null <<<"$ruleset"
fi

repo_secrets="$(gh secret list --repo "$DEPLOY_REPO" --json name --jq 'length')"
if [ "$repo_secrets" != 0 ]; then
  echo "WARNING: $DEPLOY_REPO has $repo_secrets repository-level secret(s). Move them to the stage or prod environment." >&2
fi

cat <<EOF

Done. Now set the environment secrets (each command reads the value from the prompt or stdin):

  for env in stage prod; do
    gh secret set RELEASE_READ_TOKEN --repo $DEPLOY_REPO --env \$env
    for name in OWNER_DATABASE_URL DB_CA_CERT SYSTEM_DATABASE_URL RUNTIME_DATABASE_URL TOKEN_SECRET ENCRYPTION_KEY \\
                CONSOLE_SYSTEM_DATABASE_URL CONSOLE_RUNTIME_DATABASE_URL CONSOLE_ENCRYPTION_KEY \\
                CONSOLE_INTERNAL_TOKEN_SECRET CONSOLE_OIDC_CLIENT_SECRET; do
      gh secret set \$name --repo $DEPLOY_REPO --env \$env
    done
  done
  gh secret set TICK_SECRET --repo $DEPLOY_REPO --env stage
  gh secret set CONSOLE_TICK_SECRET --repo $DEPLOY_REPO --env stage

and the environment variables (stage and prod each):

  GCP_PROJECT_ID GCP_WORKLOAD_IDENTITY_PROVIDER GCP_SERVICE_ACCOUNT
  SERVICE_ACCOUNT CONSOLE_SERVICE_ACCOUNT PUBLIC_BASE_URL CONSOLE_PUBLIC_BASE_URL
  CONSOLE_OIDC_ISSUER CONSOLE_OIDC_CLIENT_ID CONSOLE_OIDC_AUDIENCE CONSOLE_IAP_AUDIENCE
  CONSOLE_OIDC_MFA_AMR (the amr value that proves a second factor; mfa for Auth0)
  GCP_REGION (stage only, optional; default asia-south1)

  gh variable set NAME --repo $DEPLOY_REPO --env stage --body "value"

For the browser and performance tests (environment level; leave out what you do not run):

  gh secret set E2E_PASSWORD --repo $DEPLOY_REPO --env stage
  for env in stage perf; do
    for name in PERF_APP_PASSWORD PERF_APP_IDENTITIES PERF_CONSOLE_OPERATORS PERF_SESSION_COOKIES; do
      gh secret set \$name --repo $DEPLOY_REPO --env \$env
    done
  done
  gh secret set RELEASE_READ_TOKEN --repo $DEPLOY_REPO --env perf

  variables E2E_ORG E2E_CONSOLE CONSOLE_E2E_OPERATOR (stage, prod; shown in logs)
            PERF_TENANT (stage, perf)
            PUBLIC_BASE_URL CONSOLE_PUBLIC_BASE_URL (perf: the perf addresses)
  repository variables PROD_APP_URL PROD_CONSOLE_URL (the performance test refuses them)

  gh variable set PROD_APP_URL --repo $DEPLOY_REPO --body "https://..."
EOF
