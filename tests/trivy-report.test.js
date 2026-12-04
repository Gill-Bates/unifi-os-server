'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const { prepareTrivyReport } = require('../.github/scripts/trivy-report.js');

const imageId = `sha256:${'1'.repeat(64)}`;
const imageDigest = `sha256:${'2'.repeat(64)}`;
const imageRef = 'giiibates/unifi-os-server:5.1.42-amd64';
const vuln = (severity) => ({ VulnerabilityID: 'CVE-2024-0001', Severity: severity, PkgName: 'libx' });

function report(overrides = {}) {
  return {
    SchemaVersion: 2,
    ArtifactName: imageRef,
    ArtifactType: 'container_image',
    Metadata: {
      ImageID: imageId,
      RepoDigests: [],
      ImageConfig: {
        architecture: 'amd64',
        os: 'linux',
        history: [{ created_by: 'ARG TOKEN=hunter2hunter2' }],
        config: { Env: ['SECRET=abcdefgh12345678'] }
      }
    },
    Results: [{ Target: 'x', Vulnerabilities: [vuln('CRITICAL'), vuln('HIGH'), vuln('HIGH'), vuln('LOW')] }],
    ...overrides
  };
}

const prepare = (value, extra = {}) => prepareTrivyReport({
  raw: typeof value === 'string' ? value : JSON.stringify(value),
  arch: 'amd64', imageRef, imageId, imageDigest, ...extra
});

test('valid report: counts findings and drops build history and image environment', () => {
  const result = prepare(report());
  assert.equal(result.ok, true);
  assert.deepEqual([result.critical, result.high], [1, 2]);
  assert.doesNotMatch(result.content, /hunter2|abcdefgh|history|Env/);
  assert.equal(JSON.parse(result.content).Metadata.ImageConfig.architecture, 'amd64');
});

test('a genuine zero-finding report is ok with zero counts', () => {
  const result = prepare(report({ Results: [] }));
  assert.deepEqual([result.ok, result.critical, result.high], [true, 0, 0]);
  assert.equal(prepare(report({ Results: undefined })).ok, true);
});

test('missing, empty, malformed and wrong-shape reports are invalid, never zero', () => {
  for (const raw of [undefined, '', '   ', '{not json', '[]', '{"Results":[]}',
    JSON.stringify(report({ Results: {} })),
    JSON.stringify(report({ Results: [{ Vulnerabilities: 'x' }] }))]) {
    const result = prepare(raw);
    assert.equal(result.ok, false, String(raw));
    assert.equal(result.kind, 'invalid');
    assert.equal(result.critical, undefined);
  }
});

test('image mapping mismatches are invalid', () => {
  const cases = [
    prepare(report({ ArtifactName: 'giiibates/unifi-os-server:5.1.42-arm64' })),
    prepare(report(), { arch: 'arm64' }),
    prepare(report(), { imageId: `sha256:${'9'.repeat(64)}` }),
    prepare(report(), { imageId: '' }),
    prepare(report(), { imageDigest: undefined }),
    prepare(report({ Metadata: { ...report().Metadata, RepoDigests: [`x/y@sha256:${'3'.repeat(64)}`] } }))
  ];
  for (const result of cases) {
    assert.deepEqual([result.ok, result.kind], [false, 'invalid']);
  }
});

test('matching repo digest is accepted', () => {
  const meta = { ...report().Metadata, RepoDigests: [`giiibates/unifi-os-server@${imageDigest}`] };
  assert.equal(prepare(report({ Metadata: meta })).ok, true);
});

test('secret scanner matches block publication', () => {
  const result = prepare(report({ Results: [{ Target: 't', Secrets: [{ RuleID: 'aws', Match: 'x' }] }] }));
  assert.deepEqual([result.ok, result.kind], [false, 'unsafe']);
  assert.match(result.reason, /secret scanner/);
});

test('credential material and host paths in the remaining content block publication', () => {
  const dirty = (text) => prepare(report({ Results: [{ Target: 't', Vulnerabilities: [{ ...vuln('HIGH'), Description: text }] }] }));
  const token = 'ghp_' + 'A'.repeat(36);
  for (const text of ['-----BEGIN RSA PRIVATE KEY-----', 'AKIA' + 'B'.repeat(16), token,
    'password=correcthorse', 'built in /home/runner/work/repo']) {
    const result = dirty(text);
    assert.deepEqual([result.ok, result.kind], [false, 'unsafe'], text);
    assert.ok(!result.reason.includes(token) && !result.reason.includes('correcthorse'), 'reason never echoes the match');
  }
  assert.equal(dirty('a plain description').ok, true);
});
