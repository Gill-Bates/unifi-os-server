//
// tests/trivy-report.test.js
// Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
//

'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const { prepareTrivyReport, selectTrivyReports, validateStructure } = require('../.github/scripts/trivy-report.js');

const imageId = `sha256:${'1'.repeat(64)}`;
const imageDigest = `sha256:${'2'.repeat(64)}`;
const imageRef = 'giiibates/unifi-os-server:5.1.42-amd64';
const vuln = (severity) => ({ VulnerabilityID: 'CVE-2024-0001', Severity: severity, PkgName: 'libx' });
const osResult = (extra = {}) => ({ Target: 'x', Class: 'os-pkgs', Type: 'debian', ...extra });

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
    Results: [{ Target: 'x', Class: 'os-pkgs', Type: 'debian', Vulnerabilities: [vuln('CRITICAL'), vuln('HIGH'), vuln('HIGH'), vuln('LOW')] }],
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

test('a genuine zero-finding report needs a scanned OS package result', () => {
  const result = prepare(report({ Results: [osResult()] }));
  assert.deepEqual([result.ok, result.critical, result.high], [true, 0, 0]);
});

test('structure validation rejects incomplete scans and accepts valid zero and nonzero scans', () => {
  for (const bad of [
    report({ Results: undefined }),
    report({ Results: null }),
    report({ Results: [] }),
    report({ Results: [{ Target: 'app', Class: 'lang-pkgs', Type: 'npm' }] }),
    report({ Results: [osResult({ Vulnerabilities: [null] })] })
  ]) {
    assert.notEqual(validateStructure(bad), null);
  }
  assert.equal(validateStructure(report({ Results: [osResult()] })), null);
  assert.equal(validateStructure(report()), null);
});

test('empty, missing or OS-less results prove nothing and are invalid, not zero', () => {
  for (const results of [[], undefined, null, [{ Target: 'app', Class: 'lang-pkgs', Type: 'npm' }]]) {
    const result = prepare(report({ Results: results }));
    assert.deepEqual([result.ok, result.kind, result.critical], [false, 'invalid', undefined], JSON.stringify(results));
  }
});

test('malformed findings are invalid', () => {
  for (const bad of [null, 'CVE-1', [], { PkgName: 'a', Severity: 'HIGH' }, { ...vuln('HIGH'), Severity: 'SEVERE' },
    { ...vuln('HIGH'), PkgName: 7 }]) {
    const result = prepare(report({ Results: [osResult({ Vulnerabilities: [vuln('HIGH'), bad] })] }));
    assert.deepEqual([result.ok, result.kind], [false, 'invalid'], JSON.stringify(bad));
  }
  assert.equal(prepare(report({ Results: [{ Class: 'os-pkgs' }] })).ok, false);
});

test('only allowlisted fields are published', () => {
  const rich = { ...vuln('HIGH'), InstalledVersion: '1', FixedVersion: '2', Title: 't', PrimaryURL: 'https://e.test/x',
    Description: 'long text', CVSS: { nvd: {} }, References: ['https://e.test'], Layer: { DiffID: 'sha256:x' } };
  const result = prepare(report({
    Trivy: { Version: '0.60.0', Extra: 'x' }, CreatedAt: 'now',
    Results: [osResult({ Vulnerabilities: [rich], Packages: [{ Name: 'p' }], Misconfigurations: [{ ID: 'x' }] })]
  }));
  assert.equal(result.ok, true);
  const published = JSON.parse(result.content);
  assert.deepEqual(Object.keys(published).sort(), ['ArtifactName', 'ArtifactType', 'Metadata', 'Results', 'SchemaVersion', 'Trivy']);
  assert.deepEqual(published.Trivy, { Version: '0.60.0' });
  assert.deepEqual(Object.keys(published.Results[0].Vulnerabilities[0]).sort(),
    ['FixedVersion', 'InstalledVersion', 'PkgName', 'PrimaryURL', 'Severity', 'Title', 'VulnerabilityID']);
  assert.deepEqual(Object.keys(published.Results[0]).sort(), ['Class', 'Target', 'Type', 'Vulnerabilities']);
  assert.deepEqual([result.critical, result.high], [0, 1]);
});

test('missing, empty, malformed and wrong-shape reports are invalid, never zero', () => {
  for (const raw of [undefined, '', '   ', '{not json', '[]', '{"Results":[]}',
    JSON.stringify(report({ Results: {} })),
    JSON.stringify(report({ Results: [osResult({ Vulnerabilities: 'x' })] }))]) {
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
  const result = prepare(report({ Results: [osResult({ Target: 't', Secrets: [{ RuleID: 'aws', Match: 'x' }] })] }));
  assert.deepEqual([result.ok, result.kind], [false, 'unsafe']);
  assert.match(result.reason, /secret scanner/);
});

test('credential material and host paths in the remaining content block publication', () => {
  const dirty = (text) => prepare(report({ Results: [osResult({ Target: 't', Vulnerabilities: [{ ...vuln('HIGH'), Title: text }] })] }));
  const token = 'ghp_' + 'A'.repeat(36);
  for (const text of ['-----BEGIN RSA PRIVATE KEY-----', 'AKIA' + 'B'.repeat(16), token,
    'password=correcthorse', 'built in /home/runner/work/repo']) {
    const result = dirty(text);
    assert.deepEqual([result.ok, result.kind], [false, 'unsafe'], text);
    assert.ok(!result.reason.includes(token) && !result.reason.includes('correcthorse'), 'reason never echoes the match');
  }
  assert.equal(dirty('a plain description').ok, true);
});

function select(summary, files) {
  return selectTrivyReports({
    summary,
    readReport: (arch) => files[arch] ?? null,
    imageFor: (arch) => ({ imageRef: `giiibates/unifi-os-server:5.1.42-${arch}`, imageId, imageDigest }),
    urlFor: (arch) => `https://example.test/trivy-${arch}.json`
  });
}
const archReport = (arch) => JSON.stringify(report({
  ArtifactName: `giiibates/unifi-os-server:5.1.42-${arch}`,
  Metadata: { ...report().Metadata, ImageConfig: { architecture: arch, os: 'linux' } }
}));

test('selection: accepted report yields asset and report URL, counts kept', () => {
  const out = select({ amd64: { status: 'ok', critical: '1', high: '2' } }, { amd64: archReport('amd64') });
  assert.deepEqual(out.assets.map((a) => a.name), ['trivy-amd64.json']);
  assert.equal(out.trivy.amd64.reportUrl, 'https://example.test/trivy-amd64.json');
  assert.equal(out.trivy.amd64.status, 'ok');
  assert.deepEqual(out.warnings, []);
});

test('selection: missing file becomes invalid without asset or URL', () => {
  const out = select({ amd64: { status: 'ok', critical: '1', high: '2' } }, {});
  assert.deepEqual([out.assets.length, out.trivy.amd64.status, out.trivy.amd64.reportUrl], [0, 'invalid', undefined]);
  assert.equal(out.warnings.length, 1);
});

test('selection: count mismatch against the summary step becomes invalid', () => {
  const out = select({ amd64: { status: 'ok', critical: '0', high: '0' } }, { amd64: archReport('amd64') });
  assert.deepEqual([out.assets.length, out.trivy.amd64.status, out.trivy.amd64.reportUrl], [0, 'invalid', undefined]);
  assert.match(out.warnings[0], /counts differ/);
});

test('selection: a summary that is not ok is skipped and the input stays untouched', () => {
  const summary = { amd64: { status: 'invalid' } };
  const out = select(summary, { amd64: archReport('amd64') });
  assert.deepEqual([out.assets.length, out.warnings.length, out.trivy.amd64.reportUrl], [0, 0, undefined]);
  assert.deepEqual(summary, { amd64: { status: 'invalid' } });
});
