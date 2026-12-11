'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { selectRelease, selectSource, resolveRelease } = require('../.github/scripts/upstream-release.js');

const installer = (version, arch) => `https://fw-download.ubnt.com/data/unifi-os-server/5172-linux-${arch}-${version}-12e9e3cf.42-${arch}`;
const entry = (version, arch, extra = {}) => ({
  name: `UniFi OS Server ${version} for Linux (${arch})`, version, file_url: installer(version, arch), ...extra
});
const pair = (version) => [entry(version, 'x64'), entry(version, 'arm64')];
const feed = (...downloads) => ({ downloads: downloads.flat() });

test('requested official version resolves both architectures and newest stable version', () => {
  assert.deepEqual(selectRelease(feed(pair('6.0.24'), pair('5.1.42')), '5.1.42'), {
    version: '5.1.42', url_x64: installer('5.1.42', 'x64'), url_arm64: installer('5.1.42', 'arm64'), latest_version: '6.0.24'
  });
});

test('versions sort numerically and prereleases and foreign products are ignored', () => {
  const payload = feed(pair('5.9.9'), pair('5.10.1'), pair('5.10.2-rc.1'),
    entry('10.6.109', 'x64', { name: 'UniFi Network Application for Linux x64', file_url: 'https://evil.example/network' }),
    entry('20.0.0', 'arm64', { name: 'UniFi OS Server 20.0.0 for Windows (arm64)' }));
  assert.equal(selectRelease(payload).version, '5.10.1');
  assert.equal(selectRelease(payload).latest_version, '5.10.1');
});

test('missing requested version and missing platform report the specific release', () => {
  assert.throws(() => selectRelease(feed(pair('6.0.24')), '5.1.42'), /5\.1\.42.*not available/);
  assert.throws(() => selectRelease(feed(entry('5.1.42', 'x64')), '5.1.42'), /5\.1\.42.*missing arm64/);
  assert.throws(() => selectRelease(feed(entry('5.1.42', 'arm64'))), /5\.1\.42.*missing x64/);
});

test('an incomplete newer release cannot make an older pair eligible for latest', () => {
  const payload = feed(pair('5.1.42'), entry('6.0.24', 'x64'));
  assert.throws(() => selectRelease(payload), /6\.0\.24.*missing arm64/);
  const selected = selectRelease(payload, '5.1.42');
  assert.equal(selected.latest_version, '6.0.24');
  assert.notEqual(selected.version, selected.latest_version);
});

test('conflicting duplicate installers fail while identical duplicate records are harmless', () => {
  assert.equal(selectRelease(feed(pair('5.1.42'), entry('5.1.42', 'x64'))).version, '5.1.42');
  const duplicate = entry('5.1.42', 'x64', { file_url: installer('5.1.42', 'x64').replace('5172-', '5173-') });
  assert.throws(() => selectRelease(feed(pair('5.1.42'), duplicate)), /Conflicting.*5\.1\.42.*x64/);
});

test('installer URLs reject foreign origins, shell syntax and mismatched version or architecture', () => {
  const good = installer('5.1.42', 'x64');
  const urls = [
    good.replace('https:', 'http:'), good.replace('fw-download.ubnt.com', 'evil.example'),
    good.replace('fw-download.ubnt.com', 'fw-download.ubnt.com.evil.example'),
    good.replace('https://', 'https://user:secret@'), good.replace('.com/', '.com:443/'),
    good.replace('5.1.42', '5.1.420'), good.replace('linux-x64-', 'linux-arm64-'),
    good.replace('/data/', '/data/../'), `${good}?token=x`, `${good}#x`,
    `${good}\nversion=9.9.9`, `${good};echo`, `${good}$(id)`, `${good}\`id\``, good.replace('5172-', '%355172-')
  ];
  for (const file_url of urls) {
    assert.throws(() => selectRelease(feed(pair('5.1.42'), entry('5.1.42', 'x64', { file_url }))),
      /Invalid official installer URL.*5\.1\.42.*x64/, file_url);
  }
  for (const host of ['ui.com', 'dl.ui.com']) {
    assert.equal(selectRelease(feed(entry('5.1.42', 'x64', { file_url: good.replace('fw-download.ubnt.com', host) }),
      entry('5.1.42', 'arm64'))).version, '5.1.42');
  }
});

test('invalid inputs never become requested versions or empty release decisions', () => {
  for (const version of ['v5.1.42', '5.1', '5.1.42.1', '5.1.42\n', '5.1.42;id', null]) {
    assert.throws(() => selectRelease(feed(pair('5.1.42')), version), /three numeric components/);
  }
  assert.throws(() => selectRelease({}), /downloads array/);
  assert.throws(() => selectRelease(feed()), /No stable/);
});

test('resolver requests metadata once then probes each installer with HEAD and a timeout', async () => {
  const calls = [];
  const fetchImpl = async (url, options) => {
    calls.push({ url, options });
    return { ok: true, json: async () => feed(pair('6.0.24'), pair('5.1.42')) };
  };
  const selected = await resolveRelease({ requestedVersion: '5.1.42', fetchImpl });
  assert.equal(selected.version, '5.1.42');
  assert.deepEqual(calls.map(({ url }) => url), [
    'https://download.svc.ui.com/v1/downloads/products/slugs/unifi-os-server',
    installer('5.1.42', 'x64'), installer('5.1.42', 'arm64')
  ]);
  assert.deepEqual(calls.map(({ options }) => options.method || 'GET'), ['GET', 'HEAD', 'HEAD']);
  for (const { options } of calls) {
    assert.ok(options.signal instanceof AbortSignal);
    assert.equal(options.redirect, 'error');
  }
});

test('metadata HTTP and network errors propagate without installer requests', async () => {
  let calls = 0;
  await assert.rejects(resolveRelease({ fetchImpl: async () => {
    calls++;
    return { ok: false, status: 503 };
  } }), /metadata request failed.*503/);
  assert.equal(calls, 1);
  const failure = new Error('connection failed');
  await assert.rejects(resolveRelease({ fetchImpl: async () => { throw failure; } }), (error) => error === failure);
});

test('an unreachable installer fails resolution with version and architecture', async () => {
  const fetchImpl = async (url, options) => options.method === 'HEAD'
    ? { ok: !url.includes('linux-arm64-'), status: 404 }
    : { ok: true, json: async () => feed(pair('5.1.42')) };
  await assert.rejects(resolveRelease({ fetchImpl }), /5\.1\.42 arm64.*unreachable.*404/);
});

const HEAD = 'a'.repeat(40);
const LEGACY = 'b'.repeat(40);

test('the served major builds from the current commit and an older major from its legacy branch', () => {
  const lookupBranch = (branch) => (branch === 'legacy/v5' ? LEGACY : '');
  assert.deepEqual(selectSource({ version: '6.0.24', servedMajor: '6', headSha: HEAD, lookupBranch }),
    { major: '6', source_ref: HEAD, source_sha: HEAD });
  assert.deepEqual(selectSource({ version: '5.1.42', servedMajor: '6', headSha: HEAD, lookupBranch }),
    { major: '5', source_ref: 'legacy/v5', source_sha: LEGACY });
});

test('a missing legacy branch and a major newer than the served one fail clearly', () => {
  const none = () => '';
  assert.throws(() => selectSource({ version: '4.0.1', servedMajor: '6', headSha: HEAD, lookupBranch: none }),
    /legacy\/v4.*does not exist on origin/);
  assert.throws(() => selectSource({ version: '7.0.1', servedMajor: '6', headSha: HEAD, lookupBranch: none }),
    /newer than major 6/);
});
