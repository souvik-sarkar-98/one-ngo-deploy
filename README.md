# one-ngo-deploy

Deploys the private `one-ngo` repository to Google Cloud. This repository
is public so it can use GitHub Environments (required reviewers, environment
secrets) on the free plan. It holds **no application source**: it downloads a
built bundle from the source repository's Releases, checks it, and deploys it.

| | Source repository (private) | This repository (public) |
|---|---|---|
| Holds | Code, tests, docs | Deploy workflows and scripts |
| Runs | CI on pull requests, `Release` on merge, browser tests | `Deploy`, `Rollback`, `Cleanup`, `Lint` |
| Talks to GCP | Never | Through Workload Identity Federation, per environment |
| Secrets | GitHub App key to start deploys, browser-test password | Environment secrets for `stage` and `prod` |

## How a release flows

1. A merge to `develop` or `main` in the source repository runs its `Release`
   workflow: CI again, work out the version (`1.2.0-develop.N` or `1.2.0`),
   build both servers, attach `onengo-<version>.tgz` and its `.sha256` to a
   Release, then start `Deploy` here with `target` and `version`.
2. `Deploy` checks the request, then runs the environment job:
   - `stage`: Cloud Run, no reviewer.
   - `prod`: App Engine, after a reviewer on the `prod` environment approves.
3. Inside that job, [fetch-release](.github/actions/fetch-release/action.yml)
   gets a read-only token for the source repository, and refuses the bundle
   unless the Release and its files were made by `github-actions[bot]`, the
   sha256 matches, and `manifest.json` names the same version and commit as the
   tag. Production also needs a `stage/<version>-develop.N` tag here whose
   source commit is in the production commit's history.
4. The deploy itself is unchanged from before: migrate with the release's own
   `dist/deploy.js`, store secrets in Secret Manager, deploy with no traffic,
   smoke test, promote, smoke test again, and move traffic back on failure.
5. On success, `record` pushes `stage/<version>` or `prod/<version>` here. Those
   tags are the record of what each environment has run.

## Everyday use

- **Deploy by hand**: Actions, then `Deploy`, then "Run workflow" on `main`,
  then choose the target and type a published version. Re-deploying a version
  gets fresh App Engine versions or Cloud Run revisions; the tag is left as is.
- **Roll back**: Actions, then `Rollback`, with the previous version or revision
  names from the deploy summary. The database is not rolled back.
- **Clean up production**: Actions, then `Cleanup`. Dry run is on by default.
- **Browser tests**: run `Browser tests` in the source repository.

Everything here is public: logs, step summaries, artifacts and tags. Secrets
are masked in logs; variables are not. Never upload `bundle/` or `.release/`
as an artifact (`Lint` checks this).

## Bundle contract

```
manifest.json            { version, commit, builtAt, node }
main/package.json        runtime dependencies of the main server
main/dist/               server.js, bootstrap.js, deploy.js, product/, web/
main/app.yaml            App Engine manifest, placeholders unfilled
main/cron.yaml
console/package.json
console/dist/
console/app.yaml
```

The source repository's `.github/scripts/package-release.mjs` writes it and
refuses source maps, TypeScript, `src/` folders and filled-in manifests.

## One-time setup

The order matters: the old workflows in the source repository keep working
until step 7.

### 1. Create this repository

On github.com create an empty **public** repository (no README, no template, no
copied history). First replace `@REPLACE_WITH_MAINTAINER` in
[.github/CODEOWNERS](.github/CODEOWNERS) with your user name. Then, on the empty
repository's page, click **uploading an existing file**, drag the contents of this
folder onto the page (including the `.github` folder, and no `.pem` file), and
commit directly to `main`.

### 2. Create two GitHub Apps

Settings, Developer settings, GitHub Apps, New GitHub App. For both: no
webhook, "Only on this account", no user permissions. Generate a private key
for each and note its Client ID.

| App | Repository permissions | Install on | Key goes to |
|---|---|---|---|
| `onengo-release-dispatch` | Actions: Read and write | this repository only | source repository secret `DISPATCH_APP_PRIVATE_KEY` |
| `onengo-release-reader` | Contents: Read (or fine-grained PAT `RELEASE_READ_TOKEN`) | the source repository only | this repository's `stage` and `prod` environment secret `RELEASE_READ_TOKEN` |

Two Apps rather than one: an App's permissions apply to every repository it is
installed on, so one App would put a token that can start workflows in the
private repository into this public one. Each workflow asks for a token
narrowed to one repository and one permission, valid for that job only.

### 3. Apply this repository's settings

All of this is done in the browser, under this repository's **Settings**. The
developer guide (`docs/developer.html` in the source repository, Step 7B) gives
each click. In short, set:

- **Actions, General:** only GitHub-owned actions and `google-github-actions/*`;
  a read-only default `GITHUB_TOKEN` that cannot approve pull requests; approval
  for every outside contributor's workflow run.
- **Environments:** `stage` and `prod`, both deployable from `main` only; `prod`
  with required reviewers (and self-review blocked when there are two or more).
  Add the variable `SOURCE_REPO` to both.
- **Rules, Rulesets:** a ruleset on the default branch with a pull request and
  code-owner review, no force push, no deletion, and the `Lint` check required.
- **Secrets and variables:** the environment secrets and variables in Step 8 of
  the guide, with new values where you can (this is a good moment to rotate them).
  Keep repository-level secrets empty.

### 4. Point Google Cloud at this repository

For each project (stage with `ENVIRONMENT=stage`, then prod with `ENVIRONMENT=prod`):

```bash
PROJECT=<project> POOL=<pool> PROVIDER=<provider> DEPLOY_SA=<GCP_SERVICE_ACCOUNT> \
DEPLOY_REPO=<owner>/one-ngo-deploy REPO_ID=<repository id> OWNER_ID=<owner id> \
ENVIRONMENT=stage MODE=transition OLD_REPO=<owner>/one-ngo \
bash setup/gcp-wif.sh
```

Read `REPO_ID` and `OWNER_ID` in a browser from
`https://api.github.com/repos/<owner>/one-ngo-deploy` (the first `"id"`, and the
`"id"` inside `"owner"`).

The provider then trusts jobs from this repository's `main` that run in that
environment, matched by numeric repository ID (a repository recreated under the
same name is refused), and, for now, whatever its old condition allowed. Note
that stage now deploys from this repository's `main`, not the source
repository's `develop`.

### 5. Set up the source repository

Repository variables `DEPLOY_REPO=<owner>/one-ngo-deploy`,
`DISPATCH_APP_CLIENT_ID`, `DEPLOY_DISPATCH=false` (for now), secret
`DISPATCH_APP_PRIVATE_KEY`. For browser tests: variables `STAGE_APP_URL`,
`STAGE_CONSOLE_URL`, `PROD_APP_URL`, `PROD_CONSOLE_URL`, optional `E2E_ORG`,
`E2E_CONSOLE`, `CONSOLE_E2E_OPERATOR`, and secret `E2E_PASSWORD`. Turn on
immutable releases if the repository settings offer it.

### 6. First deploys

1. Merge to `develop` in the source repository. `Release` publishes
   `x.y.z-develop.1` without starting a deploy.
2. Here, run `Deploy` with target `stage` and that version. Check the app.
3. Negative checks (each must fail before any Google Cloud step): a malformed
   version; target `prod` with a version that has no `stage/` tag; the
   `RELEASE_READ_TOKEN` removed from `stage`.
4. Set `DEPLOY_DISPATCH` to `true` (or delete it) in the source repository and
   merge again to see the automatic dispatch.
5. Merge `develop` into `main` (merge commit or fast-forward). Approve the
   `prod` run here. Then try `Rollback` with the previous versions, and
   `Cleanup` as a dry run.

### 7. Retire the old path

- Run `setup/gcp-wif.sh` again with `MODE=final` (and `OLD_REPO`) for each project.
- Delete the old GCP secrets and variables, and any environments, from the
  source repository.

## Files

| Path | What it does |
|---|---|
| `.github/workflows/deploy.yml` | Entry point: checks the request, runs stage or prod, records the tag |
| `.github/workflows/deploy-cloudrun.yml` | Stage on Cloud Run |
| `.github/workflows/deploy-gcp.yml` | Production on App Engine |
| `.github/workflows/rollback.yml` | Moves traffic back to named versions |
| `.github/workflows/cleanup.yml` | Prunes old App Engine versions, staging files, untagged images |
| `.github/workflows/lint.yml` | actionlint, shellcheck, and this repository's rules |
| `.github/actions/fetch-release/` | Downloads and checks a release bundle |
| `.github/scripts/fetch-release.sh` | The checks themselves |
| `.github/scripts/check-stage-proof.sh` | Production only: has this been through stage? |
| `.github/scripts/check-workflows.mjs` | No `pull_request_target`, secrets only in environments, pinned actions, no bundle artifacts |
| `.github/scripts/stage-*.mjs`, `store-prod-config.mjs`, `sync-stage-secrets.sh`, `smoke-test.mjs`, `gcp-cleanup-*.sh` | Moved unchanged from the source repository |
| `setup/github-settings.sh` | Optional shortcut for step 3 (needs the GitHub CLI). The guide does the same by clicking, so you do not need it |
| `setup/gcp-wif.sh` | Workload Identity Federation trust for this repository |
