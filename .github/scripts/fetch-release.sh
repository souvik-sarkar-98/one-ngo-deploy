#!/usr/bin/env bash
# Downloads one release bundle from the private source repository and unpacks
# it into bundle/. It stops, before anything outside the runner changes, unless:
#
#   - the tag exists and its Release is published (not a draft),
#   - the Release and both of its files were made by github-actions[bot], so
#     only the source repository's release workflow could have made them,
#   - the bundle matches its sha256,
#   - bundle/manifest.json names the same version and commit as the tag.
#
# The bundle stays on the runner. It is never uploaded as an artifact: this
# repository is public, and so are its artifacts.
#
# Required: GH_TOKEN (read access to SOURCE_REPO), SOURCE_REPO (<owner>/<name>), VERSION.
# Writes source_sha to $GITHUB_OUTPUT and SOURCE_SHA to $GITHUB_ENV.

set -euo pipefail

if [ -z "${GH_TOKEN:-}" ]; then
  echo "::error::GH_TOKEN is empty. Ensure RELEASE_READ_TOKEN is configured in secrets."
  exit 1
fi

BOT='github-actions[bot]'
if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-develop\.[0-9]+)?$ ]]; then
  echo "::error::'$VERSION' is not a release version such as 1.2.0 or 1.2.0-develop.3."
  exit 1
fi
if ! [[ "$SOURCE_REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]]; then
  echo "::error::Set the SOURCE_REPO variable to <owner>/<name> of the source repository."
  exit 1
fi
asset="onengo-$VERSION.tgz"
here="$(dirname "$0")"

sha="$(bash "$here/resolve-source-tag.sh" "$VERSION")"

if ! release="$(gh api "repos/$SOURCE_REPO/releases/tags/$VERSION" 2>/dev/null)"; then
  echo "::error::$SOURCE_REPO has no published Release $VERSION."
  exit 1
fi
if ! jq -e --arg bot "$BOT" --arg a "$asset" '
    .draft == false
    and .author.login == $bot
    and ([.assets[] | select((.name == $a or .name == ($a + ".sha256")) and .uploader.login == $bot)] | length) == 2
  ' <<<"$release" >/dev/null; then
  echo "::error::Release $VERSION is a draft, lacks $asset or $asset.sha256, or was not made by the release workflow ($BOT)."
  exit 1
fi

rm -rf .release bundle
mkdir -p .release bundle
gh release download "$VERSION" --repo "$SOURCE_REPO" --dir .release --pattern "$asset" --pattern "$asset.sha256"
(cd .release && sha256sum --check --strict "$asset.sha256")
# GNU tar refuses absolute paths and ".." members by default.
tar -xzf ".release/$asset" -C bundle --no-same-owner --no-same-permissions
rm -rf .release

SOURCE_SHA="$sha" node -e '
  const { readFileSync, existsSync } = require("node:fs");
  const m = JSON.parse(readFileSync("bundle/manifest.json", "utf8"));
  if (m.version !== process.env.VERSION || m.commit !== process.env.SOURCE_SHA) {
    console.error(`::error::bundle/manifest.json says ${m.version} at ${m.commit}; the tag says ${process.env.VERSION} at ${process.env.SOURCE_SHA}.`);
    process.exit(1);
  }
  // Everything the deploy steps read: the stagers (dist/package.json, dist/server.js for the Cloud Run image),
  // the migration (dist/deploy.js) and the App Engine manifests.
  const needed = ["main/package.json", "main/app.yaml", "main/cron.yaml",
                  "main/dist/package.json", "main/dist/server.js", "main/dist/bootstrap.js", "main/dist/deploy.js",
                  "console/package.json", "console/app.yaml",
                  "console/dist/package.json", "console/dist/server.js", "console/dist/bootstrap.js"];
  const missing = needed.filter((path) => !existsSync(`bundle/${path}`));
  if (missing.length > 0) {
    console.error(`::error::The bundle is missing ${missing.join(", ")}.`);
    process.exit(1);
  }
'

echo "source_sha=$sha" >> "$GITHUB_OUTPUT"
echo "SOURCE_SHA=$sha" >> "$GITHUB_ENV"
echo "### Release \`$VERSION\` from \`${sha::10}\` (checked: author, sha256, manifest)" >> "$GITHUB_STEP_SUMMARY"
