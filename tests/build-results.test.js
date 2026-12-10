//
// tests/build-results.test.js
// Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
//

'use strict';
// Run with: node --test tests/*.test.js
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { collectBuildResults } = require('../.github/scripts/build-results.js');

const sha = (c) => `sha256:${c.repeat(64)}`;
const record = (arch, extra = {}) => ({
  arch, version: '5.1.42', digest: sha(arch === 'amd64' ? 'a' : 'b'), image_id: sha('c'), gate: 'passed', validated_image_id: sha('c'),
  diagnostics_pyz_sha256: 'e'.repeat(64), trivy_status: 'ok', trivy_critical: '0', trivy_high: '3', ...extra
});

test('joins both architectures into per-arch outputs', () => {
  const out = collectBuildResults([record('arm64'), record('amd64')], { pushed: true });
  assert.equal(out.version, '5.1.42');
  assert.equal(out.image_digest_amd64, sha('a'));
  assert.equal(out.image_digest_arm64, sha('b'));
  assert.equal(out.trivy_high_arm64, '3');
});

test('rejects a missing, duplicate, or unknown architecture', () => {
  assert.throws(() => collectBuildResults([record('amd64')], { pushed: true }), /missing build record for arm64/);
  assert.throws(() => collectBuildResults([record('amd64'), record('amd64')], { pushed: true }), /duplicate/);
  assert.throws(() => collectBuildResults([record('amd64'), record('s390x')], { pushed: true }), /unexpected/);
});

test('rejects diverging versions between architectures', () => {
  assert.throws(() => collectBuildResults([record('amd64'), record('arm64', { version: '5.1.43' })], { pushed: true }),
    /version mismatch/);
});

test('digest must match the push mode', () => {
  assert.throws(() => collectBuildResults([record('amd64', { digest: '' }), record('arm64')], { pushed: true }), /no valid digest/);
  const unpushed = [record('amd64', { digest: '' }), record('arm64', { digest: '' })];
  assert.equal(collectBuildResults(unpushed, { pushed: false }).image_digest_amd64, '');
  assert.throws(() => collectBuildResults([record('amd64'), record('arm64', { digest: '' })], { pushed: false }), /nothing was pushed/);
});

test('the diagnostics archive must be identical on both architectures', () => {
  assert.equal(collectBuildResults([record('amd64'), record('arm64')], { pushed: true }).diagnostics_pyz_sha256, 'e'.repeat(64));
  assert.throws(() => collectBuildResults([record('amd64'), record('arm64', { diagnostics_pyz_sha256: 'f'.repeat(64) })], { pushed: true }),
    /archive differs between architectures/);
});

test('a missing or malformed diagnostics archive hash is rejected', () => {
  for (const bad of ['', 'E'.repeat(64), 'e'.repeat(63), `sha256:${'e'.repeat(64)}`]) {
    assert.throws(() => collectBuildResults([record('amd64'), record('arm64', { diagnostics_pyz_sha256: bad })], { pushed: true }),
      /not 64 hex characters/, JSON.stringify(bad));
  }
  const { diagnostics_pyz_sha256: _omitted, ...without } = record('amd64');
  assert.throws(() => collectBuildResults([without, record('arm64')], { pushed: false }), /diagnostics_pyz_sha256 is missing/);
});

test('rejects values that could inject further output lines', () => {
  for (const bad of [{ version: '5.1.42\nlatest=true' }, { image_id: 'x\ny' }, { trivy_high: '1\n2' }, { trivy_status: 'ok\n' }]) {
    assert.throws(() => collectBuildResults([record('amd64', bad), record('arm64')], { pushed: true }), /invalid/, JSON.stringify(bad));
  }
});
test('a pushed image must be bound to a passed gate and its validated image ID', () => {
  const bound = (extra) => [record('amd64', extra), record('arm64')];
  for (const bad of [{ gate: '' }, { validated_image_id: sha('d') }, { validated_image_id: '' }, { image_id: '', validated_image_id: '' }]) {
    assert.throws(() => collectBuildResults(bound(bad), { pushed: true }), /not bound to a passed gate/, JSON.stringify(bad));
  }
  assert.throws(() => collectBuildResults(bound({ gate: 'failed' }), { pushed: true }), /invalid gate/);
  assert.throws(() => collectBuildResults(bound({ validated_image_id: 'nope' }), { pushed: true }), /invalid validated_image_id/);
});
test('an unpushed run needs no gate binding', () => {
  const unpushed = [record('amd64', { digest: '', gate: '', validated_image_id: '' }), record('arm64', { digest: '' })];
  assert.equal(collectBuildResults(unpushed, { pushed: false }).image_id_amd64, sha('c'));
});
const read = (...p) => fs.readFileSync(path.join(__dirname, '..', ...p), 'utf8');
const workflow = read('.github/workflows/03-docker-build.yml');
const jobBody = (name) => workflow.split(new RegExp(`^  ${name}:\\n`, 'm'))[1].split(/^  [a-z-]+:\n/m)[0];
test('image builds depend on the reusable CI gate for the same commit', () => {
  const ci = read('.github/workflows/01-ci.yml');
  assert.match(ci, /^  workflow_call:/m);
  assert.match(jobBody('ci-gate'), /uses: \.\/\.github\/workflows\/01-ci\.yml/);
  assert.match(jobBody('build'), /needs: \[ci-gate\]/);
});
test('workflow binds the pushed digest to the gate-validated image ID', () => {
  const build = jobBody('build');
  assert.match(build, /BUILD_ARTIFACTS_DIR: \$\{\{ runner\.temp \}\}\/uos-build-\$\{\{ matrix\.arch \}\}/);
  assert.match(build, /\.result == "passed" and \.arch == \$arch and \.version == \$version/);
  const push = build.split('- name: Push ${{ matrix.arch }} image')[1].split('- name: Log out')[0];
  assert.ok(push.indexOf('docker image inspect') < push.indexOf('docker push'), 'tag is re-checked before the push');
  assert.ok(push.indexOf('docker push') < push.indexOf('imagetools inspect --raw'), 'digest is checked after the push');
  assert.match(push, /\.config\.digest/);
  assert.match(build, /--arg gate "\$GATE" --arg validated_image_id "\$IMAGE_ID"/);
});
test('create-manifest publishes only config-checked digests and never a bare arch tag', () => {
  const manifest = jobBody('create-manifest');
  assert.match(manifest, /needs: \[build-results\]/);
  const publish = manifest.split('- name: Create and push manifest')[1];
  assert.ok(publish.indexOf('REGISTRY_ID" != "$VALIDATED_ID"') < publish.indexOf('docker manifest push'), 'binding check precedes any push');
  assert.match(publish, /docker manifest create "\$\{MANIFEST_TAG\}" "\$\{IMAGES\[@\]\}"/);
  assert.match(publish, /docker manifest create "\$\{IMAGE_NAME\}:latest" "\$\{IMAGES\[@\]\}"/);
  assert.match(publish, /IMAGES\+=\("\$\{IMAGE_NAME\}@\$\{DIGEST\}"\)/);
  assert.ok(publish.indexOf('docker manifest push "${MANIFEST_TAG}"') < publish.indexOf('docker manifest push "${IMAGE_NAME}:latest"'),
    'latest follows the version manifest');
  assert.match(workflow, /if: always\(\) && needs\.build\.result == 'success'/);
});
test('a major upgrade withholds auto promotion; only promote_latest=true overrides', () => {
  const publish = jobBody('create-manifest').split('- name: Create and push manifest')[1];
  assert.match(publish, /AUTO_PROMOTE" == "true" \]\] && version_is_major_upgrade "\$VERSION" "\$CURRENT_LATEST_VERSION"/);
  assert.match(publish, /true\)\n\s+PROMOTE_LATEST=true\n\s+;;/);
});
test('check-updates only dispatches the build with auto promotion and cannot publish itself', () => {
  const checks = read('.github/workflows/02-check-updates.yml');
  assert.match(checks, /promote_latest: 'auto'/);
  assert.doesNotMatch(checks, /promote_latest: 'true'/);
  assert.doesNotMatch(checks, /docker (push|manifest|buildx imagetools create|tag)|docker\/login-action/);
  assert.match(checks, /workflow_id: '03-docker-build\.yml'/);
});
