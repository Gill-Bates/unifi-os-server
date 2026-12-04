'use strict';
// Run with: node --test tests/*.test.js
const test = require('node:test');
const assert = require('node:assert/strict');
const { collectBuildResults } = require('../.github/scripts/build-results.js');

const sha = (c) => `sha256:${c.repeat(64)}`;
const record = (arch, extra = {}) => ({
  arch, version: '5.1.42', digest: sha(arch === 'amd64' ? 'a' : 'b'), image_id: sha('c'),
  trivy_status: 'ok', trivy_critical: '0', trivy_high: '3', ...extra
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

test('rejects values that could inject further output lines', () => {
  for (const bad of [{ version: '5.1.42\nlatest=true' }, { image_id: 'x\ny' }, { trivy_high: '1\n2' }, { trivy_status: 'ok\n' }]) {
    assert.throws(() => collectBuildResults([record('amd64', bad), record('arm64')], { pushed: true }), /invalid/, JSON.stringify(bad));
  }
});
