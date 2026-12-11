//
// tests/release-publish.test.js
// Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
//

'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { publishRelease, planPublication, executePublication, createGithubClient, ReleaseConflictError } = require('../.github/scripts/release-publish.js');

const assets = [
  { name: 'trivy-amd64.json', data: Buffer.from('{"a":1}\n') },
  { name: 'trivy-arm64.json', data: Buffer.from('{"b":22}\n') }
];
const digestOf = (data) => `sha256:${crypto.createHash('sha256').update(data).digest('hex')}`;
const params = { name: 'UniFi OS Server 5.1.42', body: 'body', target_commitish: 'abc', make_latest: 'true' };

// In-memory release store that records every mutation.
function fakeClient({ releases = [], digestInApi = true, corruptUploads = false } = {}) {
  const calls = [];
  let nextId = 100;
  let nextReleaseId = Math.max(0, ...releases.map((release) => release.id)) + 1;
  const client = {
    calls, releases,
    listReleases: async () => releases,
    createDraft: async (p) => {
      calls.push(['createDraft', p]);
      const release = { id: nextReleaseId++, draft: true, tag_name: p.tag_name, assets: [] };
      releases.push(release);
      return release;
    },
    publish: async (id, p) => {
      calls.push(['publish', id, p]);
      Object.assign(releases.find((r) => r.id === id), p, { draft: false });
    },
    uploadAsset: async (id, name, data) => {
      calls.push(['upload', name]);
      const stored = corruptUploads ? Buffer.concat([data, Buffer.from('x')]) : data;
      releases.find((r) => r.id === id).assets.push({
        id: nextId++, name, size: stored.length, state: 'uploaded', digest: digestInApi ? digestOf(stored) : null, data: stored
      });
    },
    deleteAsset: async (id) => {
      calls.push(['deleteAsset', id]);
      for (const r of releases) { r.assets = r.assets.filter((a) => a.id !== id); }
    },
    deleteRelease: async (id) => {
      calls.push(['deleteRelease', id]);
      const index = releases.findIndex((release) => release.id === id);
      assert.notEqual(index, -1);
      releases.splice(index, 1);
    },
    listAssets: async (id) => releases.find((r) => r.id === id).assets,
    downloadAsset: async (id) => {
      calls.push(['download', id]);
      return releases.flatMap((r) => r.assets).find((a) => a.id === id).data;
    }
  };
  return client;
}

const stored = (id, { name, data }) => ({ id, name, size: data.length, state: 'uploaded', digest: digestOf(data), data });
const run = (client) => publishRelease({ client, tagName: 'v5.1.42', params, assets });
const kinds = (client) => client.calls.map((c) => c[0]);

test('create: draft, upload both assets, verify, publish last', async () => {
  const client = fakeClient();
  assert.deepEqual(await run(client), { outcome: 'published', releaseId: 1 });
  assert.deepEqual(kinds(client), ['createDraft', 'upload', 'upload', 'download', 'download', 'publish']);
  assert.equal(client.calls[0][1].make_latest, undefined, 'make_latest is only sent on publish');
  assert.equal(client.calls.at(-1)[2].make_latest, 'true');
});

test('create: digests are computed by download when the API gives none', async () => {
  const client = fakeClient({ digestInApi: false });
  await run(client);
  assert.equal(kinds(client).filter((k) => k === 'download').length, 4, 'planning hash and pre-publish check per asset');
  assert.equal(kinds(client).at(-1), 'publish');
});

test('resume draft: uploads only the missing asset', async () => {
  const client = fakeClient({ releases: [{ id: 5, draft: true, tag_name: 'v5.1.42', assets: [stored(50, assets[0])] }] });
  assert.equal((await run(client)).releaseId, 5);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'upload'), [['upload', 'trivy-arm64.json']]);
  assert.equal(kinds(client).at(-1), 'publish');
});

test('resume draft: a mismatching draft asset is deleted and re-uploaded', async () => {
  const wrong = { ...stored(50, assets[0]), size: 3, digest: digestOf(Buffer.from('zzz')) };
  const client = fakeClient({ releases: [{ id: 5, draft: true, tag_name: 'v5.1.42', assets: [wrong, stored(51, assets[1])] }] });
  await run(client);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'deleteAsset'), [['deleteAsset', 50]]);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'upload'), [['upload', 'trivy-amd64.json']]);
});

test('published complete: success without a single mutation', async () => {
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, assets[0]), stored(71, assets[1])] }] });
  assert.deepEqual(await run(client), { outcome: 'published-complete', releaseId: 7 });
  assert.deepEqual(kinds(client), []);
});

test('replace: a published release with other assets is replaced via a verified draft', async () => {
  const old = { id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, { name: 'trivy-amd64.json', data: Buffer.from('old') })] };
  const client = fakeClient({ releases: [old] });
  const result = await publishRelease({ client, tagName: 'v5.1.42', params, assets, replaceExisting: true });
  assert.equal(result.outcome, 'published');
  const order = kinds(client);
  assert.ok(order.indexOf('createDraft') < order.indexOf('deleteRelease') && order.indexOf('deleteRelease') < order.indexOf('publish'));
});

test('replace: an identical published release is left alone', async () => {
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, assets[0]), stored(71, assets[1])] }] });
  const result = await publishRelease({ client, tagName: 'v5.1.42', params, assets, replaceExisting: true });
  assert.equal(result.outcome, 'published-complete');
  assert.deepEqual(kinds(client).filter((k) => k !== 'download'), []);
});

test('replace: beforePublish runs after verification and before the old release is deleted', async () => {
  const old = { id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, { name: 'trivy-amd64.json', data: Buffer.from('old') })] };
  const client = fakeClient({ releases: [old] });
  await publishRelease({ client, tagName: 'v5.1.42', params, assets, replaceExisting: true, beforePublish: async () => client.calls.push(['hook']) });
  const order = kinds(client);
  assert.ok(order.lastIndexOf('download') < order.indexOf('hook') && order.indexOf('hook') < order.indexOf('deleteRelease'));
});

test('replace: a failed verification never reaches beforePublish', async () => {
  const old = { id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, { name: 'trivy-amd64.json', data: Buffer.from('old') })] };
  const client = fakeClient({ releases: [old], corruptUploads: true });
  let moved = false;
  await assert.rejects(publishRelease({ client, tagName: 'v5.1.42', params, assets, replaceExisting: true, beforePublish: async () => { moved = true; } }));
  assert.equal(moved, false);
  assert.equal(kinds(client).includes('deleteRelease'), false);
});

test('replace: an identical published release does not move the tag', async () => {
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, assets[0]), stored(71, assets[1])] }] });
  let moved = false;
  await publishRelease({ client, tagName: 'v5.1.42', params, assets, replaceExisting: true, beforePublish: async () => { moved = true; } });
  assert.equal(moved, false);
});

test('published mismatch: controlled failure, nothing overwritten or deleted', async () => {
  const wrong = { ...stored(70, assets[0]), digest: digestOf(Buffer.from('other')) };
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [wrong] }] });
  await assert.rejects(run(client), (error) => error instanceof ReleaseConflictError && /digest-mismatch.*missing/.test(error.message));
  assert.deepEqual(kinds(client), []);
});

test('published release without the new assets is never modified', async () => {
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [] }] });
  await assert.rejects(run(client), ReleaseConflictError);
  assert.deepEqual(kinds(client), []);
});

test('failed verification leaves the draft unpublished', async () => {
  const client = fakeClient({ corruptUploads: true });
  await assert.rejects(run(client), /failed verification/);
  assert.ok(!kinds(client).includes('publish'));
});

test('several releases for one tag, of any kind, fail before any mutation', async () => {
  const release = (id, draft) => ({ id, draft, tag_name: 'v5.1.42', assets: [] });
  for (const releases of [[release(1, false), release(2, false)], [release(1, true), release(2, true)], [release(1, false), release(2, true)]]) {
    const client = fakeClient({ releases });
    await assert.rejects(run(client), ReleaseConflictError);
    assert.deepEqual(kinds(client), []);
  }
});

test('published release with an extra asset is a conflict and untouched', async () => {
  const extra = stored(72, { name: 'old.json', data: Buffer.from('{}') });
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [stored(70, assets[0]), stored(71, assets[1]), extra] }] });
  await assert.rejects(run(client), (error) => error instanceof ReleaseConflictError && /old\.json \(unexpected\)/.test(error.message));
  assert.deepEqual(kinds(client), []);
});

test('resume draft: an unexpected asset is deleted, then the draft is verified and published', async () => {
  const extra = stored(72, { name: 'old.json', data: Buffer.from('{}') });
  const client = fakeClient({ releases: [{ id: 5, draft: true, tag_name: 'v5.1.42', assets: [stored(50, assets[0]), stored(51, assets[1]), extra] }] });
  await run(client);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'deleteAsset'), [['deleteAsset', 72]]);
  assert.equal(kinds(client).at(-1), 'publish');
});

test('resume draft: incomplete uploads are replaced before publishing', async () => {
  const partial = { ...stored(50, assets[0]), state: 'starter', digest: null };
  const client = fakeClient({ releases: [{ id: 5, draft: true, tag_name: 'v5.1.42', assets: [partial, stored(51, assets[1])] }] });
  await run(client);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'deleteAsset'), [['deleteAsset', 50]]);
  assert.deepEqual(client.calls.filter((c) => c[0] === 'upload'), [['upload', 'trivy-amd64.json']]);
  assert.equal(kinds(client).at(-1), 'publish');
});

test('a draft whose API digest lies is caught by hashing the downloaded bytes', async () => {
  const client = fakeClient();
  const upload = client.uploadAsset;
  client.uploadAsset = async (id, name, data) => {
    await upload(id, name, data);
    const held = client.releases[0].assets.find((a) => a.name === name);
    held.data = Buffer.from('X'.repeat(data.length));
  };
  await assert.rejects(run(client), /download-mismatch/);
  assert.ok(!kinds(client).includes('publish'));
});

test('a missing explicitly required report never publishes, even with no assets', async () => {
  const client = fakeClient();
  await assert.rejects(
    publishRelease({ client, tagName: 'v5.1.42', params, assets: [], requiredNames: [assets[0].name] }),
    /trivy-amd64\.json/
  );
  await assert.rejects(
    publishRelease({ client, tagName: 'v5.1.42', params, assets: [assets[0]], requiredNames: assets.map((a) => a.name) }),
    /trivy-arm64\.json/
  );
  assert.deepEqual(kinds(client), []);
});

test('workflow publishes only validated optional reports and renders unavailable scans as Unknown', async () => {
  const fs = require('node:fs');
  const path = require('node:path');
  const workflow = fs.readFileSync(path.join(__dirname, '../.github/workflows/03-docker-build.yml'), 'utf8');
  const script = workflow.split('      - name: Publish GitHub Release (draft first)')[1]
    .split('          script: |\n')[1].split('\n  prune-registry:')[0]
    .split('\n').map((line) => line.replace(/^ {12}/, '')).join('\n');
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const imageId = `sha256:${'1'.repeat(64)}`;
  const imageDigest = `sha256:${'2'.repeat(64)}`;
  const valid = JSON.stringify({
    SchemaVersion: 2,
    ArtifactName: 'giiibates/unifi-os-server:5.1.42-amd64',
    Metadata: { ImageID: imageId, ImageConfig: { architecture: 'amd64' } },
    Results: [{ Target: 'debian', Class: 'os-pkgs', Vulnerabilities: [
      { VulnerabilityID: 'CVE-2024-0001', PkgName: 'libx', Severity: 'HIGH' }
    ] }]
  });
  for (const raw of [null, '{invalid', valid]) {
    const client = fakeClient();
    const env = { VERSION: '5.1.42', PROMOTE_LATEST: 'false', IMAGE_NAME: 'giiibates/unifi-os-server' };
    for (const arch of ['AMD64', 'ARM64']) {
      Object.assign(env, {
        [`TRIVY_${arch}_STATUS`]: 'ok', [`TRIVY_${arch}_CRITICAL`]: '0', [`TRIVY_${arch}_HIGH`]: '1',
        [`IMAGE_ID_${arch}`]: imageId, [`IMAGE_DIGEST_${arch}`]: imageDigest
      });
    }
    const localRequire = (name) => {
      if (name === 'node:fs') {
        return {
          existsSync: (file) => raw !== null && file.includes('trivy-findings-amd64/'),
          readFileSync: () => raw
        };
      }
      const loaded = require(path.join(__dirname, '..', name));
      return name.endsWith('/release-publish.js') ? { ...loaded, createGithubClient: () => client } : loaded;
    };
    await new AsyncFunction('require', 'process', 'context', 'github', 'core', 'fetch', 'console', script)(
      localRequire, { env }, { sha: 'abc', runId: 123, repo: { owner: 'o', repo: 'r' } },
      { rest: { git: { getRef: async () => { throw Object.assign(new Error('missing'), { status: 404 }); } } } },
      { warning: () => {} }, async () => { throw new Error('offline fixture'); },
      { log: () => {}, warn: () => {} }
    );
    const published = client.calls.find((call) => call[0] === 'publish')[2];
    assert.equal(kinds(client).at(-1), 'publish');
    assert.deepEqual(client.releases[0].assets.map((asset) => asset.name), raw === valid ? ['trivy-amd64.json'] : []);
    assert.match(published.body, /\| linux\/arm64 \| Unknown \| Unknown \| Scan unavailable \|/);
    assert.match(published.body, raw === valid
      ? /\| linux\/amd64 \| ✅ 0 \| ⚠️ 1 \| \[trivy-amd64.json\]/
      : /\| linux\/amd64 \| Unknown \| Unknown \| Scan unavailable \|/);
  }
});

test('releases of other tags are ignored', async () => {
  const client = fakeClient({ releases: [{ id: 9, draft: false, tag_name: 'v5.1.41', assets: [] }] });
  assert.equal((await run(client)).outcome, 'published');
});

test('github client adapter maps to the REST endpoints', async () => {
  const seen = [];
  const endpoint = (name, data = {}) => async (args) => { seen.push([name, args]); return { data }; };
  const github = {
    paginate: async (fn, args) => { seen.push(['paginate', args]); return []; },
    rest: { repos: {
      listReleases: 'listReleases', listReleaseAssets: 'listReleaseAssets',
      createRelease: endpoint('createRelease'), updateRelease: endpoint('updateRelease'), deleteRelease: endpoint('deleteRelease'),
      uploadReleaseAsset: endpoint('uploadReleaseAsset'), deleteReleaseAsset: endpoint('deleteReleaseAsset'),
      getReleaseAsset: endpoint('getReleaseAsset', new TextEncoder().encode('hi').buffer)
    } }
  };
  const client = createGithubClient(github, { owner: 'o', repo: 'r' });
  await client.createDraft({ tag_name: 't' });
  await client.publish(3, { tag_name: 't' });
  assert.equal(seen[0][1].draft, true);
  assert.equal(seen[1][1].draft, false);
  assert.equal((await client.downloadAsset(4)).toString(), 'hi');
  await client.deleteRelease(3);
  assert.deepEqual(seen.at(-1), ['deleteRelease', { owner: 'o', repo: 'r', release_id: 3 }]);
});

test('planning is read-only and a published mismatch aborts before any mutation', async () => {
  const wrong = { ...stored(70, assets[0]), digest: digestOf(Buffer.from('other')) };
  const client = fakeClient({ releases: [{ id: 7, draft: false, tag_name: 'v5.1.42', assets: [wrong] }] });
  await assert.rejects(planPublication({ client, tagName: 'v5.1.42', assets }), ReleaseConflictError);
  assert.deepEqual(kinds(client).filter((k) => k !== 'download'), []);
});

test('plan then execute: a valid plan publishes only on execute', async () => {
  const client = fakeClient();
  const publication = await planPublication({ client, tagName: 'v5.1.42', assets });
  assert.deepEqual(kinds(client), []);
  await executePublication({ client, tagName: 'v5.1.42', params, assets, publication });
  assert.equal(kinds(client).at(-1), 'publish');
});

test('resumed draft drops a stale report that is no longer expected', async () => {
  const stale = stored(60, assets[1]);
  const client = fakeClient({ releases: [{ id: 5, draft: true, tag_name: 'v5.1.42', assets: [stored(50, assets[0]), stale] }] });
  await publishRelease({ client, tagName: 'v5.1.42', params, assets: [assets[0]] });
  assert.deepEqual(client.calls.filter((c) => c[0] === 'deleteAsset'), [['deleteAsset', 60]]);
  assert.equal(client.releases[0].assets.some((a) => a.name === 'trivy-arm64.json'), false);
});
