'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const { planRelease, findAssetProblems } = require('../.github/scripts/release-state.js');

const sha = (char) => char.repeat(64);
const expected = [
  { name: 'trivy-amd64.json', size: 10, sha256: sha('a') },
  { name: 'trivy-arm64.json', size: 20, sha256: sha('b') }
];
const asset = (name, size, sha256, extra = {}) => ({ id: name.length * 7, name, size, sha256, state: 'uploaded', ...extra });
const good = () => [asset('trivy-amd64.json', 10, sha('a')), asset('trivy-arm64.json', 20, sha('b'))];

test('no release: create and upload everything', () => {
  const plan = planRelease({ release: null, expected });
  assert.equal(plan.action, 'create');
  assert.deepEqual(plan.upload, ['trivy-amd64.json', 'trivy-arm64.json']);
});

test('draft: uploads only what is missing and keeps foreign assets', () => {
  const assets = [good()[0], asset('extra.txt', 1, sha('c'))];
  const plan = planRelease({ release: { draft: true, assets }, expected });
  assert.equal(plan.action, 'resume-draft');
  assert.deepEqual(plan.upload, ['trivy-arm64.json']);
  assert.deepEqual(plan.remove, []);
});

test('draft: wrong or half-uploaded assets are replaced', () => {
  const assets = [asset('trivy-amd64.json', 10, sha('f')), asset('trivy-arm64.json', 20, sha('b'), { state: 'starter' })];
  const plan = planRelease({ release: { draft: true, assets }, expected });
  assert.deepEqual(plan.upload, ['trivy-amd64.json', 'trivy-arm64.json']);
  assert.deepEqual(plan.remove.map((a) => a.name), ['trivy-amd64.json', 'trivy-arm64.json']);
});

test('complete draft needs no upload', () => {
  const plan = planRelease({ release: { draft: true, assets: good() }, expected });
  assert.deepEqual([plan.action, plan.upload, plan.remove], ['resume-draft', [], []]);
});

test('published with all assets (plus extras) is complete and untouched', () => {
  const assets = [...good(), asset('sbom.json', 5, sha('d'))];
  const plan = planRelease({ release: { draft: false, assets }, expected });
  assert.deepEqual([plan.action, plan.upload, plan.remove], ['published-complete', [], []]);
});

test('published mismatch reports every problem and changes nothing', () => {
  const assets = [asset('trivy-amd64.json', 11, sha('a')), asset('trivy-arm64.json', 20, null)];
  const plan = planRelease({ release: { draft: false, assets }, expected });
  assert.equal(plan.action, 'published-mismatch');
  assert.deepEqual(plan.problems.map((p) => p.kind), ['size-mismatch', 'digest-unverified']);
  assert.deepEqual([plan.upload, plan.remove], [[], []]);
});

test('published release without the assets is a mismatch, not complete', () => {
  const plan = planRelease({ release: { draft: false, assets: [] }, expected });
  assert.equal(plan.action, 'published-mismatch');
  assert.deepEqual(plan.problems.map((p) => p.kind), ['missing', 'missing']);
});

test('digest mismatch is detected', () => {
  assert.deepEqual(findAssetProblems(expected, [asset('trivy-amd64.json', 10, sha('e')), good()[1]]),
    [{ name: 'trivy-amd64.json', kind: 'digest-mismatch' }]);
});

test('malformed expected assets are rejected', () => {
  assert.throws(() => planRelease({ release: null, expected: [{ name: 'x', size: 1, sha256: 'nope' }] }), TypeError);
  assert.throws(() => planRelease({ release: null, expected: [expected[0], expected[0]] }), TypeError);
});
