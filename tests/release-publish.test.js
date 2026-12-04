'use strict';
// Run with: node --test tests/*.test.js

const test = require('node:test');
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { publishRelease, createGithubClient, ReleaseConflictError } = require('../.github/scripts/release-publish.js');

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
  const client = {
    calls, releases,
    listReleases: async () => releases,
    createDraft: async (p) => {
      calls.push(['createDraft', p]);
      const release = { id: 1, draft: true, tag_name: p.tag_name, assets: [] };
      releases.push(release);
      return release;
    },
    publish: async (id, p) => {
      calls.push(['publish', id, p]);
      releases.find((r) => r.id === id).draft = false;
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
  assert.deepEqual(kinds(client), ['createDraft', 'upload', 'upload', 'publish']);
  assert.equal(client.calls[0][1].make_latest, undefined, 'make_latest is only sent on publish');
  assert.equal(client.calls[3][2].make_latest, 'true');
});

test('create: digests are computed by download when the API gives none', async () => {
  const client = fakeClient({ digestInApi: false });
  await run(client);
  assert.equal(kinds(client).filter((k) => k === 'download').length, 2);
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

test('ambiguous release state fails before any mutation', async () => {
  const two = [{ id: 1, draft: false, tag_name: 'v5.1.42', assets: [] }, { id: 2, draft: false, tag_name: 'v5.1.42', assets: [] }];
  const client = fakeClient({ releases: two });
  await assert.rejects(run(client), ReleaseConflictError);
  assert.deepEqual(kinds(client), []);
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
      createRelease: endpoint('createRelease'), updateRelease: endpoint('updateRelease'),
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
});
