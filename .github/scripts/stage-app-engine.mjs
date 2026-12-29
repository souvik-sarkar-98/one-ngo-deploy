import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

const [src, dest, service, secretConfigId] = process.argv.slice(2);
if (!src || !dest || !service || !secretConfigId) {
  console.error('Usage: node .github/scripts/stage-app-engine.mjs <server-dir> <dest> <service> <secret-config-id>');
  process.exit(1);
}
if (!/^[a-z][a-z0-9-]{0,61}[a-z0-9]$|^[a-z]$/.test(service)) {
  console.error(`Invalid App Engine service name: ${service}`);
  process.exit(1);
}
if (!/^ngo-(console-)?[a-z][a-z0-9-]*-config$/.test(secretConfigId)) {
  console.error(`Invalid Secret Manager config ID: ${secretConfigId}`);
  process.exit(1);
}

await rm(dest, { recursive: true, force: true });
await mkdir(join(dest, 'dist'), { recursive: true });
await cp(join(src, 'dist'), join(dest, 'dist'), { recursive: true });

const manifest = await readFile(join(src, 'app.yaml'), 'utf8');
const tokens = [...new Set(manifest.match(/REPLACE_WITH_[A-Z0-9_]+/g) ?? [])];
const missing = tokens.filter((token) => !process.env[token]);
if (missing.length > 0) {
  console.error(`Set these values before deploy: ${missing.join(', ')}`);
  process.exit(1);
}

const hasService = /^service:/m.test(manifest);
let resolved = hasService
  ? manifest.replace(/^service:[^\n]*$/m, `service: ${service}`)
  : `service: ${service}\n${manifest}`;
for (const token of tokens) resolved = resolved.replaceAll(token, JSON.stringify(process.env[token]));
const configIdLines = [...resolved.matchAll(/^[ \t]+SECRET_CONFIG_ID:[^\n]*$/gm)];
if (configIdLines.length !== 1) {
  console.error(`Expected exactly one SECRET_CONFIG_ID in ${src}/app.yaml; found ${configIdLines.length}.`);
  process.exit(1);
}
resolved = resolved.replace(
  /^[ \t]+SECRET_CONFIG_ID:[^\n]*$/m,
  (line) => `${line.slice(0, line.indexOf('SECRET_CONFIG_ID'))}SECRET_CONFIG_ID: ${secretConfigId}`,
);
if (resolved.includes('REPLACE_WITH_')) {
  console.error('A placeholder was still present after substitution.');
  process.exit(1);
}

// The filled manifest holds every secret value, so only the runner user may read it.
await writeFile(join(dest, 'app.yaml'), resolved, { mode: 0o600 });
await writeFile(join(dest, 'package.json'), await readFile(join(src, 'dist', 'package.json')));
await writeFile(join(dest, '.gcloudignore'), 'node_modules/\n.git/\n');
console.log(`Staged ${src} with ${tokens.length} settings filled.`);
