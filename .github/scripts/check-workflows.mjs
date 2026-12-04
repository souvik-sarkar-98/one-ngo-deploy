// Rules for the workflows in this public repository, run by lint.yml.
//
//   node .github/scripts/check-workflows.mjs
//
//   - No workflow runs on pull_request_target or workflow_run: those run with
//     this repository's secrets on behalf of code nobody has reviewed.
//   - Every workflow that reads a secret runs its jobs in an environment, so the
//     secret is scoped to that environment and gated by its rules.
//     This repository has no repository-level secrets.
//   - Release bundles never leave the runner: no workflow uploads bundle/ or
//     .release/ as an artifact, because artifacts here are public.
//   - The browser and performance tests upload no artifacts at all: their
//     reports can hold page contents, request bodies and cookies.
//   - The App Engine workflow writes no secret into an App Engine placeholder.
//     Secret values go to Secret Manager, never into app.yaml.
//   - Every third-party action is pinned to a full commit SHA.
//   - A workflow_call file is named wc-reusable-*.yml and its name starts with
//     [WC_Reusable]. Other workflows do not use that prefix.

import { readdir, readFile, stat } from 'node:fs/promises';
import { join } from 'node:path';

async function yamlFiles(dir) {
  const found = [];
  for (const name of await readdir(dir)) {
    const path = join(dir, name).replaceAll('\\', '/');
    if ((await stat(path)).isDirectory()) found.push(...await yamlFiles(path));
    else if (/\.ya?ml$/.test(name)) found.push(path);
  }
  return found;
}

const files = [
  ...await yamlFiles('.github/workflows'),
  ...await yamlFiles('.github/actions'),
];

const problems = [];
for (const file of files) {
  const text = await readFile(file, 'utf8');
  const code = text.split('\n').filter((line) => !line.trimStart().startsWith('#')).join('\n');

  if (/^\s*(pull_request_target|workflow_run)\s*:/m.test(code)) {
    problems.push(`${file}: pull_request_target and workflow_run are not allowed here.`);
  }
  const secrets = [...code.matchAll(/secrets\.([A-Z0-9_]+)/g)].map((m) => m[1]);
  if (secrets.length > 0 && file.includes('/workflows/') && !/^\s+environment:/m.test(code)) {
    problems.push(`${file}: reads ${[...new Set(secrets)].join(', ')} but declares no environment.`);
  }
  if (/actions\/upload-artifact/.test(code) && /^\s*(bundle|\.release)\b/m.test(code)) {
    problems.push(`${file}: uploads a release bundle as an artifact; artifacts here are public.`);
  }
  for (const m of code.matchAll(/uses:\s*([^\s#]+)/g)) {
    const ref = m[1];
    if (ref.startsWith('./') || ref.startsWith('../') || ref.startsWith('docker://')) continue;
    if (!/@[0-9a-f]{40}$/.test(ref)) problems.push(`${file}: ${ref} is not pinned to a commit SHA.`);
  }

  if (file.startsWith('.github/workflows/')) {
    const base = file.slice('.github/workflows/'.length);
    if (['e2e-test.yml', 'perf-test.yml'].includes(base) && /actions\/upload-artifact/.test(code)) {
      problems.push(`${file}: uploads an artifact; test reports here would be public.`);
    }
    const reusable = /^\s*workflow_call\s*:/m.test(code);
    const prefixed = base.startsWith('wc-reusable-');
    const titled = /^name:\s*['"]\[WC_Reusable\]/m.test(text);
    if (reusable && !prefixed) problems.push(`${file}: a reusable workflow must be named wc-reusable-*.yml.`);
    if (reusable && !titled) problems.push(`${file}: a reusable workflow name must start with [WC_Reusable].`);
    if (prefixed && !reusable) problems.push(`${file}: wc-reusable- is only for workflow_call workflows.`);
  }
}

const appEngine = await readFile('.github/workflows/wc-reusable-deploy-gcp.yml', 'utf8');
if (/REPLACE_WITH_(?:CONSOLE_)?(?:SYSTEM|RUNTIME|ENCRYPTION|TOKEN|INTERNAL|OIDC_CLIENT_SECRET)/.test(appEngine)) {
  problems.push('.github/workflows/wc-reusable-deploy-gcp.yml: fills a secret into an App Engine placeholder. Store it in Secret Manager instead.');
}

if (problems.length > 0) {
  console.error(problems.join('\n'));
  process.exit(1);
}
console.log(`${files.length} workflow files checked.`);
