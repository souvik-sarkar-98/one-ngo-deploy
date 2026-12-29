# one-ngo-deploy

Deploys the private `one-ngo` repository to Google Cloud. This repository
is public so it can use GitHub Environments (required reviewers, environment
secrets) on the free plan. It holds **no application source**: it downloads a
built bundle from the source repository's Releases, checks it, and deploys it.

| | Source repository (private) | This repository (public) |
|---|---|---|
| Holds | Code, tests, docs | Deploy workflows and scripts |
| Runs | CI on pull requests, `Release` on merge | `Deploy`, `Cleanup`, `Lint`, `Browser tests`, `Performance test` |
| Talks to GCP | Never | Through Workload Identity Federation, per environment |
| Secrets | GitHub App key to start deploys | Environment secrets for `stage`, `prod` and the optional `perf` |

## How a release flows

1. A merge to `develop` or `main` in the source repository runs its `Release`
   workflow: CI again, work out the version (`1.2.0-develop.N` or `1.2.0`),
   build both servers, attach `onengo-<version>.tgz` and its `.sha256` to a
   Release, then start `Deploy` here with `target` and `version`.
2. `Deploy` checks the request, then runs the environment job:
   - `stage`: App Engine service `stage` (and optionally `stage-console`), no reviewer.
   - `prod`: App Engine, after a reviewer on the `prod` environment approves.
   The `stage` environment's `PUBLIC_BASE_URL` must resolve to App Engine
   service `stage`; when deploying the console, `CONSOLE_PUBLIC_BASE_URL` must
   resolve to `stage-console` (for example, through App Engine custom-domain
   mappings). Stage does not deploy `cron.yaml`; its Cloud Scheduler jobs call
   those URLs.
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
   tags are the record of what each environment has run. It also moves
   `current/stage` or `current/prod` to the release just deployed, an earlier
   one included, so that tag always names what is serving.

## Everyday use

- **Deploy by hand**: Actions, then `Deploy`, then "Run workflow" on `main`,
  then choose the target and type a published version. Re-deploying a version
  gets fresh App Engine versions or Cloud Run revisions; the tag is left as is.
- **Go back to an earlier release**: run `Deploy` again with that version. The database is not rolled back, so the earlier release must work with the current schema.
- **Clean up**: a successful deploy prunes old non-serving App Engine versions.
  Production also cleans its deployment artifacts; stage leaves shared
  Cloud Run images untouched. To preview first, Actions, then `Cleanup`.
  Dry run is ticked until you clear it.
- **Browser tests**: Actions, then `Browser tests`, then choose the environment
  and the suite (`full` writes records, so stage only; `selected` is read-only).
  A prod run waits for a reviewer on `prod`. The tests come from the source
  commit named by `current/<environment>` (or `source_ref`).
- **Performance test**: Actions, then `Performance test`, then choose `main` or
  `console`, the environment (`stage` or `perf`, never prod) and a profile
  (`load`, `stress`, `spike`, `soak`, or `shared-session` for the console).
  Member and operator emails come from environment secrets, never from inputs.
  Database evidence (`tests/perf/db/capture.mjs` in the source repository)
  prints SQL text, so run it from a trusted machine, not here.

Both test workflows check out the source repository's `tests/e2e` or
`tests/perf` with `RELEASE_READ_TOKEN`, so that token needs Contents: Read on
the source repository (a fine-grained token or the reader App), as it already
does to fetch releases. They upload no artifacts and delete their results: the
run summary is the only record. For a Playwright HTML report or a JMeter
dashboard, run the tests locally from the source repository.
- **Managed indexes**: organisations' list views need record indexes that only
  the database owner can build. Every deploy builds them. Between deploys,
  run `Managed indexes` by hand: it builds them with the release named by
  `current/<target>`, and a run on `prod` waits for a reviewer. Nothing runs it
  on a schedule. A failed run means an index did not build; its log names it
  (`index.build_failed`).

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
  For the shared App Engine project, set `stage`'s `GCP_PROJECT_ID` to the
  same project as `prod`. The stage Workload Identity service account needs
  permission to deploy App Engine services and access the stage Secret Manager
  secrets in that project; keep stage runtime service accounts and secrets
  distinct from prod.
- **Rules, Rulesets:** a ruleset on the default branch with a pull request and
  code-owner review, no force push, no deletion, and the `Lint` check required.
- **Secrets and variables:** the environment secrets and variables in Step 8 of
  the guide, with new values where you can (this is a good moment to rotate them).
  Keep repository-level secrets empty. Both environments need the variable
  `CONSOLE_OIDC_MFA_AMR` (`mfa` for Auth0): the console refuses to start in
  production without it.
- **Scheduler ticks:** both servers scale to zero, so their scheduled work runs
  from a scheduler calling `/internal/tick`.

  | Environment | Job | Schedule | Calls | Authenticates with |
  |---|---|---|---|---|
  | `prod` | App Engine cron (`main/cron.yaml`, deployed after promotion) | every 60 minutes | main service `default` | App Engine's `X-Appengine-Cron` header |
  | `prod` | App Engine cron (same file) | every 30 minutes | `console` service | the same header |
  | `stage` | Cloud Scheduler `ngo-tick` | `0 * * * *` | `PUBLIC_BASE_URL` | stage secret `TICK_SECRET` as a bearer |
  | `stage` | Cloud Scheduler `ngo-console-tick` | `*/30 * * * *` | `CONSOLE_PUBLIC_BASE_URL` | stage secret `CONSOLE_TICK_SECRET` as a bearer |

  Configure both stage Cloud Scheduler jobs in the shared project, with these
  schedules, URLs, and bearer tokens. The App Engine deploy does not create or
  update the jobs. If they currently live in a separate stage project, recreate
  them in the shared project. Set `CONSOLE_TICK_SECRET` on `stage` to a new
  random value (for example `openssl rand -hex 32`), different
  from `TICK_SECRET`; without it the deploy warns and skips `ngo-console-tick`.
  It is also stored for the console on `prod` if you set it there, but App
  Engine cron does not need it. If an Identity-Aware Proxy or load balancer
  fronts the console address, let `POST /internal/tick` through to the service.
  App Engine cron calls the service from inside App Engine; after the first prod
  deploy, check the console's log for `Scheduler tick` every 30 minutes.
- **Test settings** (environment level, never repository level):

  | Name | Kind | Environments | Used by |
  |---|---|---|---|
  | `E2E_PASSWORD` | secret | `stage` (and `prod` if you set it) | `Browser tests`, full suite |
  | `E2E_ORG`, `E2E_CONSOLE`, `CONSOLE_E2E_OPERATOR` | variable (shown in logs) | `stage`, `prod` | `Browser tests` |
  | `PERF_APP_PASSWORD`, `PERF_APP_IDENTITIES` | secret | `stage`, `perf` | `Performance test`, main |
  | `PERF_CONSOLE_OPERATORS` | secret | `stage`, `perf` | `Performance test`, console |
  | `PERF_SESSION_COOKIES` | secret | `stage`, `perf` | `Performance test`, console with `session_cookies` |
  | `PERF_TENANT` | variable | `stage`, `perf` | `Performance test`, main (default organisation) |

  The repository-level variables `PROD_APP_URL` and `PROD_CONSOLE_URL`, if set,
  make `Performance test` refuse those addresses.
- **Optional `perf` environment**, for a separate performance deployment:
  deployable from `main` only, no reviewer. It holds only `RELEASE_READ_TOKEN`,
  the `PERF_*` settings, `SOURCE_REPO`, and `PUBLIC_BASE_URL` /
  `CONSOLE_PUBLIC_BASE_URL` (the perf addresses). Never put `OWNER_DATABASE_URL`
  or any other deploy secret in it. Nothing deploys to it, so it has no
  `current/perf` tag and its tests come from the source repository's default
  branch unless you give `source_ref`.

### 4. Point Google Cloud at this repository

For the shared App Engine project, point both environments' providers at the
same project; the `stage` and `prod` deploy service accounts still need their
own environment-specific access. Set up each environment's trust (for example,
`stage` with `ENVIRONMENT=stage`, then `prod` with `ENVIRONMENT=prod`):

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
`DISPATCH_APP_PRIVATE_KEY`. Turn on immutable releases if the repository
settings offer it. The browser and performance tests run here, not there.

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
   `prod` run here. Then deploy that same version again, and run
   `Cleanup` as a dry run.

### 7. Retire the old path

- Run `setup/gcp-wif.sh` again with `MODE=final` (and `OLD_REPO`) for each project.
- Delete the old GCP secrets and variables, and any environments, from the
  source repository.
- Delete the old test settings from the source repository: variables
  `STAGE_APP_URL`, `STAGE_CONSOLE_URL`, `PERF_APP_URL`, `PERF_CONSOLE_URL`,
  `PERF_CONSOLE_OPERATORS`, `E2E_ORG`, `E2E_CONSOLE`, `CONSOLE_E2E_OPERATOR`,
  and secrets `E2E_PASSWORD`, `PERF_APP_PASSWORD`, `PERF_DATABASE_URL`,
  `PERF_SESSION_COOKIES`. Keep `PROD_APP_URL` and `PROD_CONSOLE_URL` there only
  if something else still reads them; set them here as repository variables.

## Files

| Path | What it does |
|---|---|
| `.github/workflows/deploy.yml` | Entry point: checks the request, deploys stage or prod to App Engine, records the tag |
| `.github/workflows/wc-reusable-deploy-cloudrun.yml` | Reusable Cloud Run deploy workflow (not used by `Deploy`) |
| `.github/workflows/wc-reusable-deploy-gcp.yml` | App Engine deploy for the environment it is given |
| `.github/workflows/managed-indexes.yml` | Builds pending record indexes with the owner login and the serving release. By hand only; prod waits for a reviewer |
| `.github/workflows/e2e-test.yml` | `Browser tests`: Playwright from the source repository's `tests/e2e` against stage or prod. By hand only |
| `.github/workflows/perf-test.yml` | `Performance test`: JMeter from the source repository's `tests/perf` against the main app or the console on stage or perf. By hand only |
| `.github/workflows/cleanup.yml` | Hand run of cleanup. Dry run until you clear it |
| `.github/workflows/wc-reusable-cleanup.yml` | Deletes versions and revisions that are not serving. Deploy calls this after success |
| `.github/workflows/lint.yml` | actionlint, shellcheck, and this repository's rules |
| `.github/actions/fetch-release/` | Downloads and checks a release bundle |
| `.github/scripts/fetch-release.sh` | The checks themselves |
| `.github/scripts/check-stage-proof.sh` | Production only: has this been through stage? |
| `.github/scripts/check-workflows.mjs` | No `pull_request_target`, secrets only in environments, pinned actions, no bundle artifacts, no artifacts from the test workflows |
| `.github/scripts/stage-*.mjs`, `store-config.mjs`, `sync-secrets.sh`, `smoke-test.mjs`, `gcp-cleanup-*.sh` | Prepare a deploy, store secrets, smoke-test, and clean up |
| `setup/github-settings.sh` | Optional shortcut for step 3 (needs the GitHub CLI). The guide does the same by clicking, so you do not need it |
| `setup/gcp-wif.sh` | Workload Identity Federation trust for this repository |
