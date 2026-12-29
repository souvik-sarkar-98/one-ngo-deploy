import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmod, mkdtemp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const script = new URL('./stage-app-engine.mjs', import.meta.url);

async function stageManifest(manifest, service, secretConfigId, env = {}) {
  const root = await mkdtemp(join(tmpdir(), 'stage-app-engine-'));
  const src = join(root, 'source');
  const dest = join(root, 'output');
  await mkdir(join(src, 'dist'), { recursive: true });
  await writeFile(join(src, 'app.yaml'), manifest);
  await writeFile(join(src, 'dist', 'package.json'), '{}');
  try {
    execFileSync(process.execPath, [script.pathname, src, dest, service, secretConfigId], {
      env: { ...process.env, ...env },
      stdio: 'pipe',
    });
    return await readFile(join(dest, 'app.yaml'), 'utf8');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

test('replaces an existing service and fills manifest placeholders', async () => {
  const result = await stageManifest(
    'runtime: nodejs22\nservice: default\nenv_variables:\n  PUBLIC_BASE_URL: REPLACE_WITH_PUBLIC_BASE_URL\n  SECRET_CONFIG_ID: ngo-prod-config\n',
    'stage',
    'ngo-stage-config',
    { REPLACE_WITH_PUBLIC_BASE_URL: 'https://stage.example.test' },
  );

  assert.match(result, /^service: stage$/m);
  assert.doesNotMatch(result, /^service: default$/m);
  assert.match(result, /PUBLIC_BASE_URL: "https:\/\/stage\.example\.test"/);
  assert.match(result, /^  SECRET_CONFIG_ID: ngo-stage-config$/m);
});

test('adds a service when the source manifest omits it', async () => {
  const result = await stageManifest(
    'runtime: nodejs22\nenv_variables:\n  SECRET_CONFIG_ID: ngo-prod-config\n',
    'stage-console',
    'ngo-console-stage-config',
  );

  assert.equal((result.match(/^service:/gm) ?? []).length, 1);
  assert.match(result, /^service: stage-console$/m);
  assert.match(result, /^  SECRET_CONFIG_ID: ngo-console-stage-config$/m);
});

test('rejects an invalid App Engine service name', async () => {
  const root = await mkdtemp(join(tmpdir(), 'stage-app-engine-'));
  const src = join(root, 'source');
  const dest = join(root, 'output');
  await mkdir(join(src, 'dist'), { recursive: true });
  await writeFile(join(src, 'app.yaml'), 'runtime: nodejs22\n');
  try {
    const result = spawnSync(process.execPath, [script.pathname, src, dest, 'Stage', 'ngo-stage-config'], {
      encoding: 'utf8',
    });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /Invalid App Engine service name/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

async function cleanupCalls(environment) {
  const root = await mkdtemp(join(tmpdir(), 'gae-cleanup-'));
  const bin = join(root, 'bin');
  const calls = join(root, 'calls');
  const output = join(root, 'output');
  await mkdir(bin);
  const gcloud = join(bin, 'gcloud');
  await writeFile(gcloud, `#!/usr/bin/env bash
if [[ "$1 $2 $3" == "app services list" ]]; then
  printf 'default\\nconsole\\nstage\\nstage-console\\n'
elif [[ "$1 $2 $3" == "app versions list" ]]; then
  printf 'old\\t0\\nlive\\t1\\n'
elif [[ "$1 $2 $3" == "app versions delete" ]]; then
  printf '%s\\n' "$*" >> "$CALL_LOG"
fi
`);
  await chmod(gcloud, 0o755);

  try {
    execFileSync('bash', [new URL('./gcp-cleanup-gae.sh', import.meta.url).pathname], {
      cwd: root,
      env: {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        CALL_LOG: calls,
        GITHUB_OUTPUT: output,
        GCP_PROJECT_ID: 'example-project',
        TARGET_ENV: environment,
        DRY_RUN: 'false',
      },
      stdio: 'pipe',
    });
    return await readFile(calls, 'utf8');
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

test('stage cleanup only prunes stage App Engine services in the shared project', async () => {
  const calls = await cleanupCalls('stage');

  assert.match(calls, /--service=stage\b/);
  assert.match(calls, /--service=stage-console\b/);
  assert.doesNotMatch(calls, /--service=(default|console)\b/);
});
