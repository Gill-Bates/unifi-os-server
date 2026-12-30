//
// tests/build-results.test.js
// Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
//

'use strict';
// Run with: node --test tests/*.test.js
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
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
test('image builds require CI for the workflow and the resolved image source', () => {
  const ci = read('.github/workflows/01-ci.yml');
  assert.match(ci, /^  workflow_call:/m);
  assert.match(ci, /group: \$\{\{ github\.workflow \}\}-\$\{\{ github\.ref \}\}-\$\{\{ inputs\.source_sha \|\| 'current' \}\}/);
  assert.equal((ci.match(/ref: \$\{\{ inputs\.source_sha \|\| github\.sha \}\}/g) || []).length, 4);
  assert.match(jobBody('ci-gate'), /uses: \.\/\.github\/workflows\/01-ci\.yml/);
  assert.match(jobBody('legacy-ci'), /source_sha: \$\{\{ needs\.resolve-upstream\.outputs\.source_sha \}\}/);
  assert.match(jobBody('legacy-ci'), /needs\.resolve-upstream\.outputs\.source_sha != github\.sha/);
  const build = jobBody('build');
  assert.match(build, /needs: \[ci-gate, resolve-upstream, legacy-ci\]/);
  assert.match(build, /needs\.legacy-ci\.result == 'success'/);
  assert.match(build, /needs\.legacy-ci\.result == 'skipped' && needs\.resolve-upstream\.outputs\.source_sha == github\.sha/);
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
  assert.match(manifest, /needs: \[resolve-upstream, build-results\]/);
  const publish = manifest.split('- name: Create and push manifest')[1];
  assert.ok(publish.indexOf('REGISTRY_ID" != "$VALIDATED_ID"') < publish.indexOf('docker manifest push'), 'binding check precedes any push');
  assert.match(publish, /docker manifest create "\$\{MANIFEST_TAG\}" "\$\{IMAGES\[@\]\}"/);
  assert.match(publish, /docker manifest create "\$\{IMAGE_NAME\}:latest" "\$\{IMAGES\[@\]\}"/);
  assert.match(publish, /IMAGES\+=\("\$\{IMAGE_NAME\}@\$\{DIGEST\}"\)/);
  assert.ok(publish.indexOf('docker manifest push "${MANIFEST_TAG}"') < publish.indexOf('docker manifest push "${IMAGE_NAME}:latest"'),
    'latest follows the version manifest');
  assert.match(workflow, /if: always\(\) && needs\.build\.result == 'success'/);
});
test('the build uses only the resolved upstream version and installer URLs', () => {
  assert.match(jobBody('resolve-upstream'), /node \.github\/scripts\/upstream-release\.js/);
  assert.doesNotMatch(workflow, /force_retag|FORCE_RETAG|inputs\.url_(x64|arm64)/);
  assert.match(jobBody('build'), /VERSION: \$\{\{ needs\.resolve-upstream\.outputs\.version \}\}/);
});
test('latest is promoted only for the newest stable upstream version', () => {
  const publish = jobBody('create-manifest').split('- name: Create and push manifest')[1];
  assert.match(publish, /"\$VERSION" != "\$UPSTREAM_LATEST_VERSION" \]\]/);
  assert.ok(publish.indexOf('UPSTREAM_LATEST_VERSION" ]]') < publish.indexOf('fetch_current_latest_version'), 'upstream check precedes the Hub comparison');
});
test('check-updates only dispatches the build and cannot publish itself', () => {
  const checks = read('.github/workflows/02-check-updates.yml');
  assert.doesNotMatch(checks, /docker (push|manifest|buildx imagetools create|tag)|docker\/login-action/);
  assert.match(checks, /workflow_id: '03-docker-build\.yml'/);
});

const cleanupRequests = (scenario) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'registry-cleanup-'));
  try {
    const calls = path.join(directory, 'calls.jsonl');
    fs.writeFileSync(path.join(directory, 'curl'), `#!/usr/bin/env node
'use strict';
const fs = require('node:fs');
const args = process.argv.slice(2);
const url = args.at(-1);
const value = (flag) => args.includes(flag) ? args[args.indexOf(flag) + 1] : '';
const method = value('-X') || 'GET';
fs.appendFileSync(process.env.CLEANUP_CALLS, JSON.stringify({ method, url }) + '\\n');
const digest = (letter) => 'sha256:' + letter.repeat(64);
if (method === 'DELETE') {
  process.stdout.write('204');
} else if (url === 'https://hub.docker.com/v2/users/login/' || url.startsWith('https://auth.docker.io/token?')) {
  process.stdout.write(JSON.stringify({ token: 'test-token' }));
} else if (url.includes('/manifests/')) {
  const tag = url.split('/').at(-1);
  const amd = digest(process.env.CLEANUP_SCENARIO === 'mismatched-tag' ? 'c' : 'a');
  const body = tag === '6.0.24'
    ? { manifests: (process.env.CLEANUP_SCENARIO === 'missing-reference' ? [digest('b')] : [digest('a'), digest('b')]).map((d) => ({ digest: d })) }
    : {};
  fs.writeFileSync(value('-D'), 'Docker-Content-Digest: ' + (tag.endsWith('-amd64') ? amd : digest('b')) + '\\r\\n');
  fs.writeFileSync(value('-o'), JSON.stringify(body));
  process.stdout.write('200');
} else {
  process.stderr.write('Unexpected request: ' + method + ' ' + url);
  process.exitCode = 1;
}
`, { mode: 0o755 });
    const script = jobBody('prune-registry').split('        run: |\n')[1].split('\n      # Idempotent')[0]
      .split('\n').map((line) => line.slice(10)).join('\n');
    const result = spawnSync('bash', ['-euo', 'pipefail', '-c', script], {
      encoding: 'utf8', timeout: 10000,
      env: { ...process.env, PATH: directory + path.delimiter + process.env.PATH, TMPDIR: directory,
        CLEANUP_CALLS: calls, CLEANUP_SCENARIO: scenario, DOCKERHUB_USERNAME: 'test-user', DOCKERHUB_TOKEN: 'test-token',
        IMAGE_NAME: 'giiibates/unifi-os-server', VERSION: '6.0.24', AMD_DIGEST: sha('a'), ARM_DIGEST: sha('b') }
    });
    assert.ifError(result.error);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    return fs.readFileSync(calls, 'utf8').trim().split('\n').map((line) => JSON.parse(line));
  } finally {
    fs.rmSync(directory, { recursive: true, force: true });
  }
};

test('registry cleanup deletes only redundant architecture tags of the published build', () => {
  const requests = cleanupRequests('published');
  assert.deepEqual(requests.filter(({ method }) => method === 'DELETE').map(({ url }) => url), [
    'https://hub.docker.com/v2/repositories/giiibates/unifi-os-server/tags/6.0.24-amd64/',
    'https://hub.docker.com/v2/repositories/giiibates/unifi-os-server/tags/6.0.24-arm64/'
  ]);
});

test('registry cleanup keeps an architecture tag when its digest changed or is not in the published manifest', () => {
  for (const scenario of ['mismatched-tag', 'missing-reference']) {
    const requests = cleanupRequests(scenario);
    assert.deepEqual(requests.filter(({ method }) => method === 'DELETE').map(({ url }) => url), [
      'https://hub.docker.com/v2/repositories/giiibates/unifi-os-server/tags/6.0.24-arm64/'
    ], scenario);
  }
});

const { pruneReplacedImage } = require('../.github/scripts/prune-replaced-image.js');
const digest = (c) => `sha256:${c.repeat(64)}`;
const registryClient = ({ tags, deleteStatus = {} }) => {
  const deletes = [];
  return {
    deletes,
    listTags: async () => Object.keys(tags),
    getManifest: async (tag) => tags[tag] ? { status: 200, digest: tags[tag].digest, body: { manifests: tags[tag].children.map((d) => ({ digest: d })) } } : { status: 404 },
    deleteManifest: async (d) => { deletes.push(d); return deleteStatus[d] || 202; }
  };
};
test('replaced image: the old index and platforms go, anything a tag still references stays', async () => {
  const client = registryClient({ tags: {
    '5.1.42': { digest: digest('9'), children: [digest('3'), digest('4')] },
    latest: { digest: digest('1'), children: [digest('2'), digest('5')] }
  } });
  const result = await pruneReplacedImage({ client, indexDigest: digest('1'), childDigests: [digest('2'), digest('5')] });
  assert.deepEqual(client.deletes, []);
  assert.equal(result.kept.length, 3);
  const free = registryClient({ tags: { '5.1.42': { digest: digest('9'), children: [digest('3')] } } });
  await pruneReplacedImage({ client: free, indexDigest: digest('1'), childDigests: [digest('2'), digest('3')] });
  assert.deepEqual(free.deletes, [digest('1'), digest('2')]);
});
test('replaced image: already gone is success, every other status fails loudly', async () => {
  const gone = registryClient({ tags: {}, deleteStatus: { [digest('1')]: 404 } });
  await pruneReplacedImage({ client: gone, indexDigest: digest('1') });
  const denied = registryClient({ tags: {}, deleteStatus: { [digest('1')]: 403 } });
  await assert.rejects(pruneReplacedImage({ client: denied, indexDigest: digest('1') }), /HTTP 403/);
  await assert.rejects(pruneReplacedImage({ client: registryClient({ tags: {} }), indexDigest: 'latest' }), /Invalid digest/);
  const nothing = registryClient({ tags: {} });
  await pruneReplacedImage({ client: nothing, indexDigest: '' });
  assert.deepEqual(nothing.deletes, []);
});
test('prune-registry deletes the replaced image after the release', () => {
  const prune = jobBody('prune-registry');
  assert.match(prune, /if: needs\.create-manifest\.outputs\.replaced_index_digest != ''/);
  assert.match(prune, /node \.github\/scripts\/prune-replaced-image\.js/);
  const publish = jobBody('create-manifest').split('- name: Create and push manifest')[1];
  assert.ok(publish.indexOf('does not point at the new platform digests') > publish.indexOf('docker manifest push "${MANIFEST_TAG}"'));
});
test('a pushed image needs a valid Trivy scan, findings alone do not block', () => {
  for (const bad of [{ trivy_status: '' }, { trivy_status: 'invalid' }]) {
    assert.throws(() => collectBuildResults([record('amd64', bad), record('arm64')], { pushed: true }), /no valid Trivy scan/, JSON.stringify(bad));
  }
  assert.equal(collectBuildResults([record('amd64', { trivy_critical: '2', trivy_high: '9' }), record('arm64')], { pushed: true }).trivy_critical_amd64, '2');
  const unpushed = [record('amd64', { digest: '', trivy_status: 'invalid' }), record('arm64', { digest: '', trivy_status: '' })];
  assert.equal(collectBuildResults(unpushed, { pushed: false }).trivy_status_amd64, 'invalid');
});
